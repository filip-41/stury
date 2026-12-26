Output docs/demo/intro.gif
Set Height 760
Source docs/demo/setup.tape

Type `cat services.yaml`
Sleep 300ms
Enter
Sleep 1400ms

Type `stury check --schema service.schema.json services.yaml`
Sleep 300ms
Enter
Sleep 1800ms

Type `stury edit '.services[2].replicas = 4' services.yaml > fixed.yaml`
Sleep 300ms
Enter
Sleep 1000ms

Type `diff -U 1 services.yaml fixed.yaml`
Sleep 300ms
Enter
Sleep 1600ms

Type `stury --jq -c '.services[]' fixed.yaml | stury --from ndjson --sql --with owners=owners.csv --to table \`
Enter
Type `  "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas FROM input AS s JOIN owners AS o ON o.team = s.team GROUP BY o.owner ORDER BY replicas DESC"`
Sleep 300ms
Enter
Sleep 3200ms

Hide
Type `rm -f fixed.yaml`
Enter
