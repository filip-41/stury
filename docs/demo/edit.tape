Output docs/demo/edit.gif
Set Height 640
Source docs/demo/setup.tape

Type `cat deploy.yaml`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury edit '.replicas = 5 | .ports += [8443]' deploy.yaml`
Sleep 300ms
Enter
Sleep 1800ms

Type `cat page.html`
Sleep 300ms
Enter
Sleep 1200ms

Type `stury edit '(css("a.ad") | .&href) = "/sale"' page.html`
Sleep 300ms
Enter
Sleep 2600ms
