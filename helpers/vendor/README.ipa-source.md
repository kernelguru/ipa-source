# Vendored crates

`isideload/` is isideload 0.6.0 (https://github.com/nab138/isideload, commit 5e16c74, MIT, see
`isideload/LICENSE`) with one change by ipa-source, marked "ipa-source patch" in
`src/dev/device_type.rs`: a process-wide default platform for developer-services calls that pass
no device type, so ipas-sideload can provision and sign apps for tvOS (Apple TV).
