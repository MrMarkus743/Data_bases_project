import argparse
import os
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Self

import etl_loader
import psutil
import psycopg

REPORT_PATH = Path("docs") / "analysis" / "stage_3_benchmark.md"

DB_METRICS_SQL = """
WITH counts(table_name, row_count) AS (
    SELECT 'clients', COUNT(*) FROM clients
    UNION ALL SELECT 'loans', COUNT(*) FROM loans
    UNION ALL SELECT 'credit_profiles', COUNT(*) FROM credit_profiles
    UNION ALL SELECT 'loan_financial_state', COUNT(*) FROM loan_financial_state
    UNION ALL SELECT 'joint_applications', COUNT(*) FROM joint_applications
    UNION ALL SELECT 'guarantors', COUNT(*) FROM guarantors
    UNION ALL SELECT 'collaterals', COUNT(*) FROM collaterals
)
SELECT
    cnt.table_name,
    cnt.row_count,
    pg_table_size(c.oid) AS data_bytes,
    pg_indexes_size(c.oid) AS index_bytes,
    pg_total_relation_size(c.oid) AS total_bytes
FROM counts cnt
JOIN pg_class c ON c.relname = cnt.table_name
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
ORDER BY total_bytes DESC;
"""


class MemorySampler:
    """Фоновый замер потребления оперативной памяти (RSS) процессом Python."""

    def __init__(self, interval: float = 0.2) -> None:
        self._process = psutil.Process(os.getpid())
        self._interval = interval
        self._stop_event = threading.Event()
        self._thread = threading.Thread(target=self._sample, daemon=True)
        self.baseline_mb = 0.0
        self.samples_mb: list[float] = []

    def _current_rss_mb(self) -> float:
        return self._process.memory_info().rss / (1024 * 1024)

    def _sample(self) -> None:
        while not self._stop_event.wait(self._interval):
            self.samples_mb.append(self._current_rss_mb())

    def __enter__(self) -> Self:
        self.baseline_mb = self._current_rss_mb()
        self.samples_mb.append(self.baseline_mb)
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._stop_event.set()
        self._thread.join()
        self.samples_mb.append(self._current_rss_mb())

    @property
    def peak_mb(self) -> float:
        return max(self.samples_mb) if self.samples_mb else 0.0

    @property
    def avg_mb(self) -> float:
        return sum(self.samples_mb) / len(self.samples_mb) if self.samples_mb else 0.0


def format_size(num_bytes: int) -> str:
    """Форматирует байты в читаемый вид (B, KB, MB, GB)."""
    value = float(num_bytes)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1024 or unit == "GB":
            return f"{value:.2f} {unit}"
        value /= 1024
    return f"{value:.2f} GB"


def format_duration(seconds: float) -> str:
    """Форматирует длительность в секундах (и минутах при >= 60 сек)."""
    if seconds < 60:
        return f"{seconds:.2f} сек"
    minutes, rem = divmod(seconds, 60)
    return f"{seconds:.2f} сек ({int(minutes)} мин {rem:.2f} сек)"


def reset_database(database_url: str) -> None:
    """Очищает таблицы данных перед повторным бенчмарком, сохраняя справочник целей."""
    with psycopg.connect(database_url) as conn:
        with conn.cursor() as cur:
            cur.execute(
            "TRUNCATE clients, loans, credit_profiles, loan_financial_state, "
            "joint_applications, guarantors, collaterals RESTART IDENTITY;"
            )
        conn.commit()


def collect_db_metrics(database_url: str) -> list[tuple[str, int, int, int, int]]:
    """Снимает точное количество строк и размер таблиц/индексов в PostgreSQL."""
    with psycopg.connect(database_url) as conn, conn.cursor() as cur:
        cur.execute(DB_METRICS_SQL)
        return [
            (str(t), int(r), int(d), int(i), int(tot))
            for t, r, d, i, tot in cur.fetchall()
        ]


def build_report(
    source_path: str,
    wall_sec: float,
    cpu_sec: float,
    mem: MemorySampler,
    db_rows: list[tuple[str, int, int, int, int]],
) -> str:
    """Формирует готовый Markdown-отчёт по результатам бенчмарка."""
    row_map = {table: count for table, count, _, _, _ in db_rows}
    loans_count = row_map.get("loans", 0)
    total_db_rows = sum(count for _, count, _, _, _ in db_rows)

    total_data_bytes = sum(d for _, _, d, _, _ in db_rows)
    total_index_bytes = sum(i for _, _, _, i, _ in db_rows)
    total_disk_bytes = sum(tot for _, _, _, _, tot in db_rows)

    loans_per_sec = loans_count / wall_sec if wall_sec > 0 else 0.0
    rows_per_sec = total_db_rows / wall_sec if wall_sec > 0 else 0.0
    cpu_util_pct = (cpu_sec / wall_sec * 100) if wall_sec > 0 else 0.0
    ram_delta_mb = max(0.0, mem.peak_mb - mem.baseline_mb)
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    lines = [
        "# Нагрузочный бенчмарк потоковой ETL-загрузки (Этап 3)",
        "",
        f"- **Дата замера:** {timestamp}",
        f"- **Источник:** `{source_path}`",
        f"- **Размер чанка:** `{etl_loader.CHUNK_SIZE:,}` строк",
        "- **Протокол:** PostgreSQL `COPY FROM STDIN (FORMAT CSV)` (`psycopg3`)",
        "",
        "## 1. Производительность и системные ресурсы",
        "",
        "| Метрика | Значение |",
        "| :--- | :--- |",
        f"| Время выполнения (Wall Time) | {format_duration(wall_sec)} |",
        f"| Процессорное время (CPU Time) | {format_duration(cpu_sec)} |",
        f"| Средняя загрузка CPU процесса Python | {cpu_util_pct:.1f}% |",
        f"| Базовая память Python (до старта) | {mem.baseline_mb:.1f} MB |",
        (
            f"| Пиковая память Python (Peak RSS) | {mem.peak_mb:.1f} MB "
            f"(+{ram_delta_mb:.1f} MB) |"
        ),
        f"| Средняя память Python (Avg RSS) | {mem.avg_mb:.1f} MB |",
        f"| Загружено договоров (`loans`) | {loans_count:,} |",
        f"| Всего записано строк (7 таблиц 3НФ) | {total_db_rows:,} |",
        f"| Скорость (займов/сек) | {loans_per_sec:,.0f} |",
        f"| Скорость (строк БД/сек) | {rows_per_sec:,.0f} |",
        (
            f"| Суммарный размер семи таблиц БД "
            f"(данные / индексы / всего) | "
            f"{format_size(total_data_bytes)} / "
            f"{format_size(total_index_bytes)} / "
            f"**{format_size(total_disk_bytes)}** |"
        ),
        "",
        "## 2. Дисковый профиль таблиц PostgreSQL",
        "",
        "| Таблица | Строк | Данные | Индексы | Всего | Доля индексов |",
        "| :--- | ---: | ---: | ---: | ---: | ---: |",
    ]

    for table, count, data_b, idx_b, tot_b in db_rows:
        idx_share = (idx_b / tot_b * 100) if tot_b > 0 else 0.0
        lines.append(
            f"| `{table}` | {count:,} | {format_size(data_b)} | "
            f"{format_size(idx_b)} | {format_size(tot_b)} | {idx_share:.1f}% |"
        )

    total_idx_share = (
        total_index_bytes / total_disk_bytes * 100
        if total_disk_bytes > 0
        else 0.0
    )
    lines.append(
        f"| **ИТОГО** | **{total_db_rows:,}** | **{format_size(total_data_bytes)}** | "
        f"**{format_size(total_index_bytes)}** | **{format_size(total_disk_bytes)}** | "
        f"**{total_idx_share:.1f}%** |"
    )
    return "\n".join(lines) + "\n"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Бенчмарк потокового ETL-конвейера Lending Club."
    )
    parser.add_argument(
        "--sample",
        action="store_true",
        help="Запуск на фикстуре tests/fixtures/sample_100.csv",
    )
    parser.add_argument(
        "--reset",
        action="store_true",
        help=(
            "Очистить таблицы загрузки (TRUNCATE) перед запуском; "
            "справочник loan_purposes сохранится"
        ),
    )
    parser.add_argument(
        "--save",
        action="store_true",
        help=f"Сохранить отчёт в {REPORT_PATH}",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    use_sample = args.sample or not os.path.exists(etl_loader.DATA_FILE)
    source_path = etl_loader.SAMPLE_FILE if use_sample else etl_loader.DATA_FILE
    database_url = etl_loader.get_database_url()

    if args.reset:
        print("🧹 Очистка таблиц перед бенчмарком...")
        reset_database(database_url)

    with MemorySampler() as mem:
        start_wall = time.perf_counter()
        start_cpu = time.process_time()
        etl_loader.run_pipeline(source_path, is_sample=use_sample)
        wall_sec = time.perf_counter() - start_wall
        cpu_sec = time.process_time() - start_cpu

    db_rows = collect_db_metrics(database_url)
    report = build_report(source_path, wall_sec, cpu_sec, mem, db_rows)

    print("\n" + report)

    if args.save:
        REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
        REPORT_PATH.write_text(report, encoding="utf-8")
        print(f"💾 Отчёт сохранён в {REPORT_PATH}")


if __name__ == "__main__":
    main()