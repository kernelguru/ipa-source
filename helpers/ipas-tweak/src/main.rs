// ipas-tweak apply <App.app> <options.json>   -> JSON report on stdout
// ipas-tweak inspect <App.app>                -> dylibs, frameworks, plugins
use std::path::Path;

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let r = match a.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["apply", app, opts] => std::fs::read_to_string(opts)
            .map_err(|e| format!("{opts}: {e}"))
            .and_then(|s| serde_json::from_str(&s).map_err(|e| format!("Optionen: {e}")))
            .and_then(|v| ipas_tweak::apply(Path::new(app), &v)),
        ["inspect", app] => ipas_tweak::inspect(Path::new(app)),
        _ => Err("ipas-tweak apply <App.app> <options.json> | inspect <App.app>".into()),
    };
    match r {
        Ok(v) => println!("{v}"),
        Err(e) => {
            println!("{}", serde_json::json!({"error": e}));
            std::process::exit(1);
        }
    }
}
