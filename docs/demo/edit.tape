Output docs/demo/edit.gif
Set Height 560
Source docs/demo/setup.tape

Type `cat config.jsonc`
Sleep 350ms
Enter
Sleep 1500ms

Type `stury edit '.port = 9090 | .hosts += ["c"]' config.jsonc`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury edit '(css("a.ad") | .&href) = "/sale"' page.html`
Sleep 350ms
Enter
Sleep 1800ms

Type `stury edit --diff '.replicas = 5' deploy.yaml`
Sleep 350ms
Enter
Sleep 2500ms
