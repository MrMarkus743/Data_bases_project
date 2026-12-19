import hashlib
import io
import os
import random
import re
import sys
import time
from typing import Any

import pandas as pd
import psycopg
from dotenv import load_dotenv
from faker import Faker

load_dotenv()

DATA_FILE = os.path.join("data", "accepted_2007_to_2018Q4.csv.gz")
SAMPLE_FILE = os.path.join("tests", "fixtures", "sample_100.csv")
CHUNK_SIZE = 50_000

GUARANTOR_RATE = 0.10
COLLATERAL_RATE = 0.08
PASSPORT_SALT = os.getenv("PASSPORT_SALT", "lc_152fz_salt_2026")

REQUIRED_ENV_VARS = (
    "POSTGRES_HOST",
    "POSTGRES_PORT",
    "POSTGRES_DB",
    "POSTGRES_USER",
    "POSTGRES_PASSWORD",
)

ZIP_PATTERN = re.compile(r"^[0-9]{3}[0-9xX]{2}$")
VIN_ALPHABET = "1234567890ABCDEFGHJKLMNPRSTUVWXYZ"
AUTO_SKIP_COLS = {
    "created_at",
    "updated_at",
    "profile_id",
    "state_id",
    "joint_application_id",
    "guarantor_id",
    "collateral_id",
}
TRIGGER_TABLES = ("clients", "loans", "joint_applications", "guarantors", "collaterals")

fake = Faker("ru_RU")
fake.seed_instance(42)
random.seed(42)


def get_database_url() -> str:
    """Собирает строку подключения к PostgreSQL из переменных .env."""
    missing = [var for var in REQUIRED_ENV_VARS if not os.getenv(var)]
    if missing:
        raise RuntimeError(f"В .env отсутствуют переменные: {', '.join(missing)}")
    return (
        f"postgresql://{os.environ['POSTGRES_USER']}:{os.environ['POSTGRES_PASSWORD']}"
        f"@{os.environ['POSTGRES_HOST']}:{os.environ['POSTGRES_PORT']}/{os.environ['POSTGRES_DB']}"
    )


def load_purpose_map(conn: psycopg.Connection) -> dict[str, int]:
    """Загружает справочник целей кредита из таблицы loan_purposes (seed.sql)."""
    with conn.cursor() as cur:
        cur.execute("SELECT purpose_name, purpose_id FROM loan_purposes;")
        mapping = {name.lower(): pid for name, pid in cur.fetchall()}
    if not mapping:
        raise RuntimeError("Таблица loan_purposes пуста. Сначала примените sql/seed.sql.")
    
    if "other" not in mapping:
        raise RuntimeError(
            "В таблице loan_purposes отсутствует категория 'other'. "
            "Проверьте sql/seed.sql."
        )
    
    return mapping


def get_table_specs(conn: psycopg.Connection, table_name: str) -> list[tuple[Any, ...]]:
    """Читает список колонок и их типы напрямую из схемы PostgreSQL."""
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT column_name, data_type, character_maximum_length,
                   numeric_precision, numeric_scale
            FROM information_schema.columns
            WHERE table_schema = 'public' AND table_name = %s
            ORDER BY ordinal_position;
            """,
            (table_name,),
        )
        return [row for row in cur.fetchall() if row[0] not in AUTO_SKIP_COLS]


def set_user_triggers(conn: psycopg.Connection, enable: bool) -> None:
    """Временно отключает или включает пользовательские триггеры на время COPY."""
    action = "ENABLE" if enable else "DISABLE"
    with conn.cursor() as cur:
        for table in TRIGGER_TABLES:
            cur.execute(f"ALTER TABLE {table} {action} TRIGGER USER;")


def copy_df(conn: psycopg.Connection, table_name: str, df: pd.DataFrame) -> None:
    """Выгружает DataFrame в таблицу PostgreSQL через COPY ... FROM STDIN (FORMAT CSV)."""
    if df.empty:
        return
    buf = io.StringIO()
    df.to_csv(buf, index=False, header=False)
    buf.seek(0)

    cols_sql = ", ".join(df.columns)
    copy_sql = f"COPY {table_name} ({cols_sql}) FROM STDIN WITH (FORMAT CSV)"
    with conn.cursor() as cur, cur.copy(copy_sql) as copy:
        while block := buf.read(65_536):
            copy.write(block)


def clean_base_chunk(df: pd.DataFrame, purpose_map: dict[str, int]) -> tuple[pd.DataFrame, int, int]:
    """Отсекает служебные строки CSV и нормализует переименованные поля."""
    raw_count = len(df)
    df = df[df["loan_amnt"].notna()].copy()
    df["loan_id"] = pd.to_numeric(df["id"], errors="coerce")
    df = df[df["loan_id"].notna()].copy()
    df["loan_id"] = df["loan_id"].astype("int64")
    dropped = raw_count - len(df)

    if "desc" in df.columns:
        df["descr"] = df["desc"]

    extracted_term = df["term"].astype("string").str.extract(r"(\d+)")[0]
    terms = pd.to_numeric(extracted_term, errors="coerce")
    invalid_terms = ~terms.isin([36, 60])
    if invalid_terms.any():
        bad_values = df.loc[invalid_terms, "term"].value_counts(dropna=False).head(5).to_dict()
        raise ValueError(f"Недопустимые значения term (ожидаются 36 или 60 месяцев): {bad_values}")
    df["term_months"] = terms.astype("int16")

    application_types = df["application_type"].astype("string").str.strip().str.lower()
    invalid_types = ~application_types.isin(["individual", "joint app"])
    if invalid_types.any():
        bad_values = df.loc[invalid_types, "application_type"].value_counts(dropna=False).head(5).to_dict()
        raise ValueError(f"Недопустимые значения application_type: {bad_values}")
    df["application_type"] = application_types.map({"individual": "Individual", "joint app": "Joint"})

    other_id = purpose_map["other"]
    mapped_purpose = df["purpose"].astype("string").str.lower().str.strip().map(purpose_map)
    purpose_fallbacks = int(mapped_purpose.isna().sum())

    if purpose_fallbacks:
        mapped_purpose = mapped_purpose.fillna(other_id)

    df["purpose_id"] = mapped_purpose.astype("int16")

    df["grade"] = df["grade"].astype("string").str.strip().str.upper().str.slice(0, 1)
    df["pymnt_plan"] = df["pymnt_plan"].astype("string").str.strip().str.lower().str.slice(0, 1)
    df["initial_list_status"] = df["initial_list_status"].astype("string").str.strip().str.lower().str.slice(0, 1)
    df["debt_settlement_flag"] = df["debt_settlement_flag"].astype("string").str.strip().str.upper().str.slice(0, 1)

    if "addr_state" in df.columns:
        df["addr_state"] = df["addr_state"].astype("string").str.strip().str.upper().str.slice(0, 2)
    if "zip_code" in df.columns:
        zips = df["zip_code"].astype("string").str.strip()
        df["zip_code"] = zips.where(zips.str.match(ZIP_PATTERN, na=False))

    return df, dropped, purpose_fallbacks


def prepare_for_table(df: pd.DataFrame, specs: list[tuple[Any, ...]]) -> pd.DataFrame:
    """Приводит столбцы DataFrame к точным типам и ограничениям таблицы PostgreSQL."""
    out = pd.DataFrame(index=df.index)
    for col, dtype, max_len, precision, scale in specs:
        if col not in df.columns:
            out[col] = pd.NA
            continue
        series = df[col]

        if dtype == "bigint":
            out[col] = pd.to_numeric(series, errors="coerce").astype("Int64")
        elif dtype == "smallint":
            num = pd.to_numeric(series, errors="coerce").round()
            out[col] = num.where((num >= 0) & (num <= 32_767)).astype("Int16")
        elif dtype == "numeric":
            if not pd.api.types.is_numeric_dtype(series):
                series = series.astype("string").str.replace("%", "", regex=False).str.strip()
            num = pd.to_numeric(series, errors="coerce").round(scale) + 0.0
            if col != "bc_open_to_buy":
                num = num.where(num >= 0)
            max_val = 10 ** (precision - scale)
            out[col] = num.where(num.abs() < max_val)
        elif dtype == "date":
            out[col] = pd.to_datetime(series, format="%b-%Y", errors="coerce").dt.date
        else:
            text = series.astype("string").str.replace("\x00", "", regex=False).str.strip()
            text = text.replace("", pd.NA)
            out[col] = text.str.slice(0, max_len) if max_len else text
    return out


def build_synthetic_tables(
    loan_ids: list[int],
    loan_amnts: list[float],
    names_pool: list[str],
) -> tuple[pd.DataFrame, pd.DataFrame]:
    """Генерирует синтетических поручителей (152-ФЗ) и залоги для части договоров."""
    guarantors: list[tuple[Any, ...]] = []
    collaterals: list[tuple[Any, ...]] = []

    for loan_id, amnt in zip(loan_ids, loan_amnts):
        if random.random() < GUARANTOR_RATE:
            passport = f"{random.randint(1000, 9999)}{random.randint(100000, 999999)}"
            p_hash = hashlib.sha256(f"{passport}{PASSPORT_SALT}".encode()).hexdigest()
            phone = (
                f"+7 ({random.randint(900, 999)}) "
                f"{random.randint(100, 999)}-{random.randint(10, 99)}-{random.randint(10, 99)}"
            )
            guarantors.append((
                loan_id,
                random.choice(names_pool),
                p_hash,
                phone,
                round(random.uniform(40_000, 200_000), 2),
                random.choice(("Супруг(а)", "Родственник", "Партнёр")),
            ))

        if random.random() < COLLATERAL_RATE:
            col_type = random.choice(("Автомобиль", "Недвижимость", "Оборудование"))
            vin = "".join(random.choices(VIN_ALPHABET, k=17)) if col_type == "Автомобиль" else None
            cadastral = (
                f"77:{random.randint(1, 99):02d}:{random.randint(1000000, 9999999)}:{random.randint(100, 9999)}"
                if col_type == "Недвижимость"
                else None
            )
            base_amnt = amnt if pd.notna(amnt) and amnt > 0 else 10_000.0
            collaterals.append((
                loan_id,
                col_type,
                f"Обеспечение по договору ({col_type.lower()})",
                round(base_amnt * random.uniform(1.1, 1.6), 2),
                vin,
                cadastral,
            ))

    guarantors_df = pd.DataFrame(
        guarantors,
        columns=["loan_id", "full_name", "passport_hash", "phone", "income", "relationship"],
    )
    collaterals_df = pd.DataFrame(
        collaterals,
        columns=["loan_id", "collateral_type", "description", "appraised_value", "vin", "cadastral_number"],
    )
    return guarantors_df, collaterals_df


def load_chunk(
    conn: psycopg.Connection,
    df: pd.DataFrame,
    specs: dict[str, list[tuple[Any, ...]]],
    client_seq: int,
    names_pool: list[str],
) -> tuple[int, dict[str, int]]:
    """Распределяет чанк по 7 таблицам 3НФ и загружает их с соблюдением FK."""
    n_loans = len(df)
    df = df.copy()
    df["client_id"] = range(client_seq, client_seq + n_loans)
    client_seq += n_loans

    primary_clients = df[["client_id", "addr_state", "zip_code"]]

    joint_df = df[df["application_type"] == "Joint"].copy()
    n_joint = len(joint_df)
    if n_joint > 0:
        joint_df["co_client_id"] = range(client_seq, client_seq + n_joint)
        client_seq += n_joint
        co_clients = joint_df[["co_client_id", "addr_state", "zip_code"]].rename(
            columns={"co_client_id": "client_id"}
        )
        all_clients = pd.concat([primary_clients, co_clients], ignore_index=True)
    else:
        all_clients = primary_clients

    guarantors_df, collaterals_df = build_synthetic_tables(
        df["loan_id"].tolist(),
        df["loan_amnt"].tolist(),
        names_pool,
    )

    with conn.transaction():
        copy_df(conn, "clients", prepare_for_table(all_clients, specs["clients"]))
        copy_df(conn, "loans", prepare_for_table(df, specs["loans"]))
        copy_df(conn, "credit_profiles", prepare_for_table(df, specs["credit_profiles"]))
        copy_df(conn, "loan_financial_state", prepare_for_table(df, specs["loan_financial_state"]))
        if n_joint > 0:
            copy_df(conn, "joint_applications", prepare_for_table(joint_df, specs["joint_applications"]))
        copy_df(conn, "guarantors", guarantors_df)
        copy_df(conn, "collaterals", collaterals_df)

    counts = {
        "clients": len(all_clients),
        "loans": n_loans,
        "joint": n_joint,
        "guarantors": len(guarantors_df),
        "collaterals": len(collaterals_df),
    }
    return client_seq, counts


def sync_sequences(conn: psycopg.Connection) -> None:
    """Синхронизирует счётчики IDENTITY после прямой загрузки ID через COPY."""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT setval(pg_get_serial_sequence('clients', 'client_id'), "
            "COALESCE(MAX(client_id), 1)) FROM clients;"
        )
        cur.execute(
            "SELECT setval(pg_get_serial_sequence('loans', 'loan_id'), "
            "COALESCE(MAX(loan_id), 1)) FROM loans;"
        )


def run_pipeline(source_path: str, is_sample: bool = False) -> None:
    """Запускает потоковую загрузку Lending Club в PostgreSQL."""
    if not os.path.exists(source_path):
        raise FileNotFoundError(f"Файл не найден: {source_path}")

    start_time = time.perf_counter()
    database_url = get_database_url()
    names_pool = [fake.name() for _ in range(2_000)]

    totals = {
        "clients": 0, "loans": 0, "joint": 0, "guarantors": 0,
        "collaterals": 0, "dropped": 0, "purpose_fallback": 0,
    }
    client_seq = 1

    print(f"🚀 Запуск ETL. Источник: {source_path}")

    with psycopg.connect(database_url) as conn:
        purpose_map = load_purpose_map(conn)
        tables = ("clients", "loans", "credit_profiles", "loan_financial_state", "joint_applications")
        specs = {t: get_table_specs(conn, t) for t in tables}

        with conn.cursor() as cur:
            cur.execute("SELECT EXISTS (SELECT 1 FROM loans);")
            if cur.fetchone()[0]:
                raise RuntimeError("Таблица loans не пуста. Для полной загрузки нужна пустая целевая БД.")

        set_user_triggers(conn, enable=False)
        conn.commit()
        try:
            reader: Any = (
                [pd.read_csv(source_path, low_memory=False)]
                if is_sample
                else pd.read_csv(source_path, chunksize=CHUNK_SIZE, low_memory=False)
            )
            for idx, raw_chunk in enumerate(reader, start=1):
                clean_chunk, dropped, purpose_fallbacks = clean_base_chunk(raw_chunk, purpose_map)
                totals["dropped"] += dropped
                totals["purpose_fallback"] += purpose_fallbacks
                if clean_chunk.empty:
                    continue

                client_seq, counts = load_chunk(conn, clean_chunk, specs, client_seq, names_pool)
                for key, value in counts.items():
                    totals[key] += value
                print(f"📦 Чанк #{idx}: загружено займов {totals['loans']:,} (отсеяно строк: {totals['dropped']})")

            sync_sequences(conn)
            conn.commit()
        finally:
            set_user_triggers(conn, enable=True)
            conn.commit()

    elapsed = time.perf_counter() - start_time
    speed = totals["loans"] / elapsed if elapsed > 0 else 0
    print(
        f"✅ Загрузка завершена за {elapsed:.2f} сек. ({speed:,.0f} займов/сек)\n"
        f"   clients: {totals['clients']:,} | loans: {totals['loans']:,} | "
        f"joint: {totals['joint']:,} | guarantors: {totals['guarantors']:,} | "
        f"collaterals: {totals['collaterals']:,} | purpose -> other: {totals['purpose_fallback']:,} | "
        f"отсеяно мусорных строк: {totals['dropped']:,}"
    )


if __name__ == "__main__":
    use_sample = "--sample" in sys.argv or not os.path.exists(DATA_FILE)
    run_pipeline(SAMPLE_FILE if use_sample else DATA_FILE, is_sample=use_sample)
