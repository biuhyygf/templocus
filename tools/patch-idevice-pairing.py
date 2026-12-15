"""Add Locus's cancellable Network.framework pairing bridge to pinned idevice.

The pinned upstream FFI advertises using raw mDNS. On iOS Locus advertises
through NWListener instead. The bridge mirrors the pinned implementation,
but reports its listening port/TXT and connection to Swift. It deliberately
uses a distinct symbol so a mismatched vendored header cannot silently call
the upstream function with the wrong ABI.
"""
from pathlib import Path
import sys

source = Path(sys.argv[1])
text = source.read_text(encoding="utf-8")
marker = '#[unsafe(no_mangle)]\n#[allow(clippy::too_many_arguments)]\npub unsafe extern "C" fn pairable_host_accept_with_options('
if text.count(marker) != 1:
    raise SystemExit("Unexpected idevice pairing source")
body = text[text.index(marker):]
body = body.replace('fn pairable_host_accept_with_options(', 'fn locus_pairable_host_accept(', 1)
old_args = '''    allows_pinless_pairing: bool,
    pin_callback: Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>,
    pin_context: *mut c_void,
    cancel: *const PairableHostCancel,
    out_host_alt_irk: *mut u8,
    out_peer_device: *mut *mut RpPairingPeerDeviceC,
    out_pairing_file: *mut *mut RpPairingFileHandle,
'''
new_args = '''    pin_callback: Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>,
    pin_context: *mut c_void,
    listening_callback: Option<extern "C" fn(u16, *const c_char, *const c_char, *const c_char, *const c_char, *const c_char, *const c_char, *mut c_void)>,
    listening_context: *mut c_void,
    connected_callback: Option<extern "C" fn(*mut c_void)>,
    connected_context: *mut c_void,
    cancel: *const PairableHostCancel,
    out_host_alt_irk: *mut u8,
    out_pairing_file: *mut *mut RpPairingFileHandle,
'''
if body.count(old_args) != 1:
    raise SystemExit("Unexpected idevice pairing arguments")
body = body.replace(old_args, new_args, 1)
body = body.replace('    let ctx = PinCtx(pin_context);', '    let ctx = PinCtx(pin_context);\n    let listening_ctx = PinCtx(listening_context);\n    let connected_ctx = PinCtx(connected_context);', 1)
body = body.replace('host_info.allows_pinless_pairing = allows_pinless_pairing;', 'host_info.allows_pinless_pairing = false;', 1)
start = body.index('        // Advertise the pairable-host mDNS service so the device can find us.')
end = body.index('        let pair = async {', start)
body = body[:start] + '''        // Swift publishes this exact identity through Network.framework.
        let txt = host_info.mdns_txt_records(&service_identifier);
        let value = |key: &str| txt.iter().find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str()).unwrap_or("");
        let identifier_c = CString::new(service_identifier.as_str()).unwrap_or_default();
        let name_c = CString::new(name.as_str()).unwrap_or_default();
        let model_c = CString::new(model.as_str()).unwrap_or_default();
        let auth_c = CString::new(value("authTag")).unwrap_or_default();
        let ver_c = CString::new(value("ver")).unwrap_or_default();
        let min_c = CString::new(value("minVer")).unwrap_or_default();
        if let Some(cb) = listening_callback {
            cb(port, identifier_c.as_ptr(), name_c.as_ptr(), model_c.as_ptr(),
               auth_c.as_ptr(), ver_c.as_ptr(), min_c.as_ptr(), listening_ctx.0);
        }

''' + body[end:]
needle = '''            let socket = RpPairingSocket::new_device(stream);'''
body = body.replace(needle, '''            if let Some(cb) = connected_callback { cb(connected_ctx.0); }

''' + needle, 1)
start = body.index('        if let Ok(rx) = mdns.shutdown()')
end = body.index('        result.map(', start)
body = body[:start] + body[end:]
body = body.replace('Ok((rpf, host_alt_irk, peer_device)) => {', 'Ok((rpf, host_alt_irk, _peer_device)) => {', 1)
old_peer = '''            if !out_peer_device.is_null() {
                unsafe {
                    *out_peer_device = Box::into_raw(Box::new(peer_device_to_c(&peer_device)))
                };
            }
'''
if body.count(old_peer) != 1:
    raise SystemExit("Unexpected idevice peer output")
body = body.replace(old_peer, '', 1)
if text.count('locus_pairable_host_accept'):
    raise SystemExit("Pairing bridge already present")
source.write_text(text + '\n' + body, encoding="utf-8")
