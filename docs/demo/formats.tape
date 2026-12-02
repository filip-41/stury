Output docs/demo/formats.gif
Set Height 400
Source docs/demo/setup.tape

Type `stury --to markdown 'select(.country == "NO") | {city, population}' cities.csv`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury --to yaml . server.toml`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury -c '.feed.entry | {id: .&id, ns: .@namespace, title}' feed.xml`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury --jsonpath -r '$.feed.entry.title' feed.xml`
Sleep 350ms
Enter
Sleep 2500ms
