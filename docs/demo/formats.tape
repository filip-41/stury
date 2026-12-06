Output docs/demo/formats.gif
Set Height 600
Source docs/demo/setup.tape

Type `cat cities.csv`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury --infer --sql --to markdown "SELECT country, COUNT(*) AS cities, SUM(population) AS pop`
Enter
Type `  FROM input GROUP BY country ORDER BY pop DESC" cities.csv`
Sleep 300ms
Enter
Sleep 1800ms

Type `cat server.toml`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury --to yaml . server.toml`
Sleep 300ms
Enter
Sleep 1800ms

Type `stury fmt --infer --to parquet cities.csv | stury --from parquet -c 'select(.country == "NO")'`
Sleep 300ms
Enter
Sleep 2600ms
