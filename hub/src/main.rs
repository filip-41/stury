use std::net::IpAddr;
use std::path::PathBuf;
use std::sync::Arc;

use clap::Parser;
use tokio::net::TcpListener;

use stury_hub::api::{AppState, build_router};
use stury_hub::ffi;
use stury_hub::mcp;
use stury_hub::workspace::Workspace;

#[derive(Parser, Debug, PartialEq, Eq)]
#[command(
    name = "stury-hub",
    version,
    about = "Single-binary local data studio and MCP server for spreadsheets, tabular, and config files powered by stury",
    after_help = "SUBCOMMANDS:\n  stury-hub mcp [DIR] [--state-dir PATH] [--read-only]\n      Run the MCP JSON-RPC 2.0 server over stdio (stdout = protocol, stderr = diagnostics)"
)]
struct ServeArgs {
    /// Directory to mount as the sandboxed workspace (defaults to current directory)
    #[arg(default_value = ".")]
    dir: PathBuf,

    /// Port to bind HTTP server on
    #[arg(long, default_value_t = 7420)]
    port: u16,

    /// Host interface to bind on
    #[arg(long, default_value = "127.0.0.1")]
    host: String,

    /// Additional allowed Host header values (comma-separated, e.g. for reverse proxies)
    #[arg(long, value_delimiter = ',')]
    allowed_hosts: Vec<String>,

    /// Disable embedded web UI routes (API, /mcp, and /healthz only)
    #[arg(long, default_value_t = false)]
    no_ui: bool,

    /// Do not automatically open the browser on startup
    #[arg(long, default_value_t = false)]
    no_open: bool,

    /// Mount workspace in read-only mode (disables disk commits)
    #[arg(long, default_value_t = false)]
    read_only: bool,

    /// Override workspace state directory (defaults to <DIR>/.stury-hub)
    #[arg(long)]
    state_dir: Option<PathBuf>,
}

#[derive(Parser, Debug, PartialEq, Eq)]
#[command(
    name = "stury-hub mcp",
    version,
    about = "Run stury-hub as an MCP JSON-RPC 2.0 server over stdio"
)]
struct McpArgs {
    /// Directory to mount as the sandboxed workspace (defaults to current directory)
    #[arg(default_value = ".")]
    dir: PathBuf,

    /// Override workspace state directory (defaults to <DIR>/.stury-hub)
    #[arg(long)]
    state_dir: Option<PathBuf>,

    /// Mount workspace in read-only mode (disables disk commits)
    #[arg(long, default_value_t = false)]
    read_only: bool,
}

#[derive(Debug, PartialEq, Eq)]
enum ParsedCli {
    Serve(ServeArgs),
    Mcp(McpArgs),
}

fn parse_cli_from<I, T>(iter: I) -> Result<ParsedCli, clap::Error>
where
    I: IntoIterator<Item = T>,
    T: Into<std::ffi::OsString> + Clone,
{
    let raw: Vec<std::ffi::OsString> = iter.into_iter().map(Into::into).collect();
    if raw.get(1).and_then(|s| s.to_str()) == Some("mcp") {
        let mut mcp_argv = Vec::with_capacity(raw.len().saturating_sub(1));
        mcp_argv.push(std::ffi::OsString::from("stury-hub mcp"));
        mcp_argv.extend_from_slice(&raw[2..]);
        McpArgs::try_parse_from(mcp_argv).map(ParsedCli::Mcp)
    } else {
        ServeArgs::try_parse_from(raw).map(ParsedCli::Serve)
    }
}

fn open_browser(url: &str) {
    #[cfg(target_os = "macos")]
    let _ = std::process::Command::new("open").arg(url).spawn();
    #[cfg(target_os = "linux")]
    let _ = std::process::Command::new("xdg-open").arg(url).spawn();
    #[cfg(target_os = "windows")]
    let _ = std::process::Command::new("cmd")
        .args(["/C", "start", "", url])
        .spawn();
}

fn display_url(ip: IpAddr, port: u16) -> String {
    match ip {
        IpAddr::V4(v4) if v4.is_unspecified() => format!("http://127.0.0.1:{port}"),
        IpAddr::V4(v4) => format!("http://{v4}:{port}"),
        IpAddr::V6(v6) if v6.is_unspecified() => format!("http://[::1]:{port}"),
        IpAddr::V6(v6) => format!("http://[{v6}]:{port}"),
    }
}

fn verify_libstury_abi() {
    let actual = ffi::abi_version();
    if actual != ffi::STURY_ABI_VERSION {
        eprintln!(
            "stury-hub: fatal: libstury ABI version mismatch (expected {}, found {}). Rebuild libstury via `make build-capi-static`.",
            ffi::STURY_ABI_VERSION,
            actual
        );
        std::process::exit(1);
    }
}

async fn wait_for_shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut sig) => {
                sig.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {}
        _ = terminate => {}
    }
}

fn main() {
    verify_libstury_abi();

    let cli = match parse_cli_from(std::env::args_os()) {
        Ok(c) => c,
        Err(e) => e.exit(),
    };

    match cli {
        ParsedCli::Mcp(args) => {
            let ws = match Workspace::open_with_state_dir(
                &args.dir,
                args.state_dir.as_deref(),
                args.read_only,
            ) {
                Ok(w) => Arc::new(w),
                Err(e) => {
                    eprintln!(
                        "stury-hub mcp: failed to open workspace '{}': {e}",
                        args.dir.display()
                    );
                    std::process::exit(1);
                }
            };
            if let Err(e) = mcp::run_stdio_server(ws) {
                eprintln!("stury-hub mcp: stdio error: {e}");
                std::process::exit(1);
            }
        }
        ParsedCli::Serve(args) => {
            let rt = match tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(e) => {
                    eprintln!("stury-hub: failed to start async runtime: {e}");
                    std::process::exit(1);
                }
            };
            rt.block_on(run_serve(args));
        }
    }
}

async fn run_serve(args: ServeArgs) {
    let ws = match Workspace::open_with_state_dir(
        &args.dir,
        args.state_dir.as_deref(),
        args.read_only,
    ) {
        Ok(w) => Arc::new(w),
        Err(e) => {
            eprintln!(
                "stury-hub: failed to open workspace '{}': {e}",
                args.dir.display()
            );
            std::process::exit(1);
        }
    };

    let listener = match TcpListener::bind((args.host.as_str(), args.port)).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("stury-hub: failed to bind {}:{}: {e}", args.host, args.port);
            std::process::exit(1);
        }
    };

    let actual_addr = match listener.local_addr() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("stury-hub: failed to query local socket address: {e}");
            std::process::exit(1);
        }
    };
    let url = display_url(actual_addr.ip(), actual_addr.port());

    if !actual_addr.ip().is_loopback() {
        eprintln!(
            "WARNING: stury-hub is bound to non-loopback address {actual_addr} with NO authentication!"
        );
        eprintln!(
            "         Any client able to reach this interface can read/write exposed workspace files."
        );
        eprintln!(
            "         Consider --read-only or placing stury-hub behind an authenticating reverse proxy."
        );
    }

    eprintln!(
        "stury-hub v{} (libstury {})",
        env!("CARGO_PKG_VERSION"),
        ffi::version()
    );
    eprintln!(
        "  workspace : {} {}",
        args.dir.display(),
        if args.read_only {
            "(read-only)"
        } else {
            "(read-write)"
        }
    );
    eprintln!("  state dir : {}", ws.state_dir().display());
    eprintln!(
        "  listening : {url}{}",
        if args.no_ui {
            " (API & MCP only, --no-ui)"
        } else {
            ""
        }
    );
    eprintln!("  mcp url   : {url}/mcp");

    if !args.no_open && !args.no_ui {
        open_browser(&url);
    }

    let state = AppState::new(ws, args.no_ui, args.host, actual_addr)
        .with_allowed_hosts(args.allowed_hosts);
    let shutdown_state = state.clone();
    let app = build_router(state);

    if let Err(e) = axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            wait_for_shutdown_signal().await;
            shutdown_state.trigger_shutdown();
        })
        .await
    {
        eprintln!("stury-hub: server error: {e}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_backwards_compatible_and_mcp_subcommand() {
        let def = parse_cli_from(["stury-hub"]).unwrap();
        assert!(matches!(def, ParsedCli::Serve(a) if a.dir == std::path::Path::new(".") && a.port == 7420));

        let custom = parse_cli_from([
            "stury-hub",
            "./demo",
            "--port",
            "8123",
            "--no-ui",
            "--read-only",
            "--state-dir",
            "/tmp/custom-state",
            "--allowed-hosts",
            "studio.internal,data.local:8443",
        ])
        .unwrap();
        assert!(matches!(
            custom,
            ParsedCli::Serve(a)
                if a.dir == std::path::Path::new("./demo")
                    && a.port == 8123
                    && a.no_ui
                    && a.read_only
                    && a.state_dir == Some(PathBuf::from("/tmp/custom-state"))
                    && a.allowed_hosts == vec!["studio.internal".to_string(), "data.local:8443".to_string()]
        ));

        let mcp_def = parse_cli_from(["stury-hub", "mcp"]).unwrap();
        assert!(matches!(
            mcp_def,
            ParsedCli::Mcp(a) if a.dir == std::path::Path::new(".") && !a.read_only && a.state_dir.is_none()
        ));

        let mcp_custom = parse_cli_from([
            "stury-hub",
            "mcp",
            "./finance",
            "--read-only",
            "--state-dir",
            "/tmp/mcp-state",
        ])
        .unwrap();
        assert!(matches!(
            mcp_custom,
            ParsedCli::Mcp(a)
                if a.dir == std::path::Path::new("./finance")
                    && a.read_only
                    && a.state_dir == Some(PathBuf::from("/tmp/mcp-state"))
        ));
    }
}
