#[derive(Debug, Clone)]
pub enum DeveloperDeviceType {
    Any,
    Ios,
    Tvos,
    Watchos,
}

impl DeveloperDeviceType {
    pub fn url_segment(&self) -> &'static str {
        match self {
            DeveloperDeviceType::Any => "",
            DeveloperDeviceType::Ios => "ios/",
            DeveloperDeviceType::Tvos => "tvos/",
            DeveloperDeviceType::Watchos => "watchos/",
        }
    }
}

// ipa-source patch: process-wide default platform for calls that pass no device type
// (the whole sign flow does), so Apple TV apps can be provisioned for tvOS.
static DEFAULT_DEVICE_TYPE: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(1);

/// ipa-source patch: platform used whenever a developer-services call passes `None`.
pub fn set_default_device_type(t: DeveloperDeviceType) {
    let v = match t {
        DeveloperDeviceType::Any => 0,
        DeveloperDeviceType::Ios => 1,
        DeveloperDeviceType::Tvos => 2,
        DeveloperDeviceType::Watchos => 3,
    };
    DEFAULT_DEVICE_TYPE.store(v, std::sync::atomic::Ordering::Relaxed);
}

fn default_device_type() -> DeveloperDeviceType {
    match DEFAULT_DEVICE_TYPE.load(std::sync::atomic::Ordering::Relaxed) {
        0 => DeveloperDeviceType::Any,
        2 => DeveloperDeviceType::Tvos,
        3 => DeveloperDeviceType::Watchos,
        _ => DeveloperDeviceType::Ios,
    }
}

pub fn dev_url(endpoint: &str, device_type: impl Into<Option<DeveloperDeviceType>>) -> String {
    format!(
        "https://developerservices2.apple.com/services/QH65B2/{}{}.action?clientId=XABBG36SBA",
        device_type.into().unwrap_or_else(default_device_type).url_segment(),
        endpoint,
    )
}
