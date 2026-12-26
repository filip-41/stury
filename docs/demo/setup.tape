# Sourced by each tape: run them from the repository root after `cargo build --profile release-cli --bin stury`.
Set Shell "zsh"
Set FontSize 16
Set Width 1220
Set Padding 24
Set BorderRadius 8
Set TypingSpeed 32ms
Set Theme "Catppuccin Mocha"
Hide
Type `export PATH="$PWD/target/release-cli:$PATH" && PROMPT='%F{cyan}$%f ' && PROMPT2='%F{240}>%f ' && (command -v bat >/dev/null && alias cat='bat --color=always --style=plain --theme="Catppuccin Mocha"' || true) && alias diff='diff --color=always' && unsetopt PROMPT_SP && cd playground/files && clear`
Enter
Show
