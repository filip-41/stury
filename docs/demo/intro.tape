Output docs/demo/intro.gif
Set Height 310
Source docs/demo/setup.tape

Type `stury edit '.replicas = 5 | .image = "web:1.5"' deploy.yaml`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury -c '[css("a.story") | {href: .&href, title: .}]' page.html`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury schema diff v1.schema.json v2.schema.json`
Sleep 350ms
Enter
Sleep 3000ms
