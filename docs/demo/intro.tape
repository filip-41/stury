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

Type `stury edit '.services[].replicas |= tonumber' services.yaml > fixed.yaml`
Sleep 300ms
Enter
Sleep 1000ms

Type `diff -U 1 services.yaml fixed.yaml`
Sleep 300ms
Enter
Sleep 1600ms

Type `stury --sql --to table "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas`
Enter
Type `  FROM ~jq('.services[]') AS s JOIN 'owners.csv' AS o ON o.team = s.team`
Enter
Type `  GROUP BY o.owner ORDER BY replicas DESC" fixed.yaml`
Sleep 300ms
Enter
Sleep 3200ms

Hide
Type `rm -f fixed.yaml`
Enter
