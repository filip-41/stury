Output docs/demo/logs.gif
Set Height 580
Source docs/demo/setup.tape

Type `cat events.ndjson`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury --skip-bad --quarantine /tmp/bad.ndjson -c '.id' events.ndjson`
Sleep 300ms
Enter
Sleep 1800ms

Type `stury -c '{record, at, text}' /tmp/bad.ndjson`
Sleep 300ms
Enter
Sleep 1400ms

Type `stury --explain 'select(.ms >= 100) | .url' access.ndjson`
Sleep 300ms
Enter
Sleep 1800ms

Type `stury --each -c '{image, replicas}' project/deploy/*.yaml`
Sleep 300ms
Enter
Sleep 2600ms
