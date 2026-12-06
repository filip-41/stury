Output docs/demo/schema.gif
Set Height 660
Source docs/demo/setup.tape

Type `cat users.ndjson`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury check --schema user.schema.json users.ndjson`
Sleep 300ms
Enter
Sleep 2000ms

Type `stury check --filter '.nmae' --schema user.schema.json`
Sleep 300ms
Enter
Sleep 1600ms

Type `cat v1.schema.json v2.schema.json`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury schema diff --compat backward v1.schema.json v2.schema.json`
Sleep 300ms
Enter
Sleep 2600ms
