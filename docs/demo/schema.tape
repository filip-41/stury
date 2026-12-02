Output docs/demo/schema.gif
Set Height 530
Source docs/demo/setup.tape

Type `stury check --schema user.schema.json users.ndjson`
Sleep 350ms
Enter
Sleep 2000ms

Type `stury schema sample --count 2 --seed 1 user.schema.json`
Sleep 350ms
Enter
Sleep 1600ms

Type `stury diff old.json new.json`
Sleep 350ms
Enter
Sleep 2500ms
