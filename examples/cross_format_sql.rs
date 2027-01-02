//! Multi-format SQL join across CSV, Parquet, Apache ORC, Apache Avro, and optional SQLite.
//!
//! Run with: `cargo run --example cross_format_sql [optional.sqlite]`

use std::sync::Arc;

use stury::host::OwnedReadAt;
use stury::ops::query::{
    AvroTableSource, CsvTableSource, OrcTableSource, ParquetTableSource, QueryEngine,
    SqliteTableSource,
};
use stury::{FormatId, WriteOptions, convert};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let orders_csv = b"order_id,team_id,amount\n1,10,120\n2,20,85\n3,10,60\n".to_vec();
    let teams_csv = b"team_id,name\n10,core\n20,data\n";
    let regions_csv = b"team_id,region\n10,eu\n20,us\n";
    let tiers_csv = b"team_id,tier\n10,gold\n20,silver\n";

    // Build real Parquet, ORC, and Avro payloads in memory using stury's writers.
    let (teams_parquet, _) = convert(
        teams_csv,
        FormatId::Csv,
        FormatId::Parquet,
        None,
        &WriteOptions::default(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )?;
    let (regions_orc, _) = convert(
        regions_csv,
        FormatId::Csv,
        FormatId::Orc,
        None,
        &WriteOptions::default(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )?;
    let (tiers_avro, _) = convert(
        tiers_csv,
        FormatId::Csv,
        FormatId::Avro,
        None,
        &WriteOptions::default(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )?;

    let engine = QueryEngine::new()
        .with_primary(Arc::new(CsvTableSource::from_bytes(orders_csv)?))
        .with_table(
            "teams",
            Arc::new(ParquetTableSource::from_read_at(Arc::new(
                OwnedReadAt::from_vec(teams_parquet),
            ))?),
        )
        .with_table(
            "regions",
            Arc::new(OrcTableSource::from_read_at(Arc::new(
                OwnedReadAt::from_vec(regions_orc),
            ))?),
        )
        .with_table("tiers", Arc::new(AvroTableSource::from_bytes(tiers_avro)?));

    let sql = "SELECT t.name, r.region, a.tier, SUM(o.amount) AS total \
               FROM _ AS o \
               JOIN teams AS t ON o.team_id = t.team_id \
               JOIN regions AS r ON o.team_id = r.team_id \
               JOIN tiers AS a ON o.team_id = a.team_id \
               GROUP BY t.name, r.region, a.tier \
               ORDER BY total DESC";

    let res = engine.query_sql_serial(sql)?;
    for row in res.rows() {
        println!("{row:?}");
    }

    // Optionally attach the first user table of an existing SQLite database.
    if let Some(path) = std::env::args().nth(1) {
        let bytes = std::fs::read(&path)?;
        let sqlite_src = SqliteTableSource::from_bytes(bytes)?;
        let sres = QueryEngine::new()
            .with_primary(Arc::new(sqlite_src))
            .query_sql_serial("SELECT * FROM _ LIMIT 5")?;
        println!("sqlite ({path}): {} row(s)", sres.row_count());
    }

    Ok(())
}
