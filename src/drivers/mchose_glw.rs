//! MCHOSE keyboards on the common 2.4 GHz receiver 3837:3033 (product string "MCHOSE <model> 2.4G":
//! G75 V2, G87 V2, K99 V3, and the K87S, which speaks another protocol and is not read).
//!
//! Protocol as documented by the original C++ BatteryHub (GPL-3.0, src/drivers/mchose_keyboard.cpp),
//! read off MCHOSE's own M HUB web driver ("Channel:Keyboard" GLW class: _simpleGetCommand /
//! getFuncConfig / parseBaseFuncConfigStruct) and confirmed there on a real G75 V2 receiver;
//! implemented here from those facts. "GLW" frames on the id-less 64-byte collection 0001:0000 (the
//! FF31:0074 collection answers the same frames):
//!
//!   request  55 CC 00 SS LL OO OO 00 ...   (64 bytes, no report id)
//!            SS = checksum = (LL + offset + payload) & FF; reads have no payload
//!   reply    AA CC 00 SS LL OO OO 00 | payload from byte 8
//!   05       "func config" read, offset 0, 56 bytes: payload[32] bits 0..6 = level %, bit 7 = charging
//!
//! Only this read is sent. The keyboard decides on its own when to sleep, so the receiver is asked at
//! most every ASK_EVERY and the last reading is kept in between. A receiver that never answered
//! (a K87S, or a dead link) is not shown.
//!
//! `3837:300D` is not a receiver but the MIX87-III's own USB id (its USB bus-reported name is
//! "Mix 87-III"): it exposes a keyboard, a consumer/mouse and this vendor collection. The wired-only
//! model answers the func-config read with a constant `0x10` in the battery byte and never reports
//! charging, which used to show as a frozen 16 %. A battery model on its cable does report charging,
//! so that id is listed only while it reports charging; the wired-only keyboard is left out.
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::device::{DeviceKind, DeviceStatus, PollContext};
use crate::hid::{self, HidColl, HidDev};
use crate::util::{Deadline, sleep_ms};

const VID: u16 = 0x3837;
/// The common receiver, and the MIX87-III's own USB id (`cable`: listed only while charging).
const MODELS: [(u16, &str, bool); 2] = [(0x3033, "MCHOSE keyboard", false), (0x300D, "MCHOSE Mix 87-III", true)];
const FLAG_REQUEST: u8 = 0x55;
const FLAG_REPLY: u8 = 0xAA;
pub const CMD_FUNC_CONFIG: u8 = 0x05;
const PAYLOAD: usize = 8;
const BATTERY: usize = 32;
const READ_SIZE: u8 = 56;
const ASK_EVERY: Duration = Duration::from_secs(10 * 60);

/// Read request (report id 0 first): `cmd`, `size` bytes at offset 0.
pub fn request(cmd: u8, size: u8) -> [u8; 9] {
    // checksum = size + offset (0) with no payload
    [0x00, FLAG_REQUEST, cmd, 0x00, size, size, 0x00, 0x00, 0x00]
}

/// (level %, charging) from a func-config reply (report id 0 stripped by the reader).
pub fn parse_func_config(r: &[u8]) -> Option<(i32, bool)> {
    if r.len() < PAYLOAD + BATTERY + 1 || r[0] != FLAG_REPLY || r[1] != CMD_FUNC_CONFIG || r[5] != 0 || r[6] != 0 {
        return None;
    }
    let size = r[4] as usize;
    if size < BATTERY + 1 || PAYLOAD + size > r.len() {
        return None;
    }
    let sum = r[4..8].iter().chain(&r[PAYLOAD..PAYLOAD + size]).fold(0u8, |a, &b| a.wrapping_add(b));
    if sum != r[3] {
        return None;
    }
    let b = r[PAYLOAD + BATTERY];
    let level = (b & 0x7F) as i32;
    (level <= 100).then_some((level, b & 0x80 != 0))
}

/// "MCHOSE G75 V2 2.4G" -> "MCHOSE G75 V2".
pub fn display_name(product: &str, fallback: &str) -> String {
    let n = product.trim().trim_end_matches(" 2.4G").trim();
    if n.is_empty() { fallback.into() } else { n.to_string() }
}

fn query(c: &HidColl) -> Option<(i32, bool)> {
    let d = HidDev::open(c)?;
    for attempt in 0..2 {
        if attempt > 0 {
            sleep_ms(150);
        }
        d.flush();
        if !d.write(&request(CMD_FUNC_CONFIG, READ_SIZE)) {
            continue;
        }
        let end = Deadline::in_ms(500);
        while !end.passed() {
            let Some(r) = d.read(end.left_ms()) else { break };
            if let Some(v) = parse_func_config(&r) {
                return Some(v);
            }
        }
    }
    None
}

struct State {
    asked: Option<Instant>,
    last: Option<((i32, bool), u64)>,
}

static STATE: Mutex<[State; 2]> = Mutex::new([State { asked: None, last: None }, State { asked: None, last: None }]);

pub fn poll(ctx: &mut PollContext) {
    for (at, (pid, fallback, cable)) in MODELS.into_iter().enumerate() {
        poll_model(ctx, at, pid, fallback, cable);
    }
}

/// Whether this id is a battery device to list: the common receiver always, the MIX87-III cable only
/// while it reports charging (a wired-only keyboard has no battery and always answers `0x10`).
fn lists(cable: bool, connected: bool, charging: bool) -> bool {
    !cable || (connected && charging)
}

fn poll_model(ctx: &mut PollContext, at: usize, pid: u16, fallback: &str, cable: bool) {
    if ctx.is_claimed(VID, pid) {
        return;
    }
    let colls = ctx.find(VID, pid, |c| {
        c.in_len() == 65 && c.out_len() == 65 && ((c.page() == 0x0001 && c.usage() == 0x0000) || (c.page() == 0xFF31 && c.usage() == 0x0074))
    });
    let Some(first) = colls.first() else { return };
    let mut states = STATE.lock().unwrap_or_else(|e| e.into_inner());
    let st = &mut states[at];
    let ask = st.asked.is_none_or(|t| t.elapsed() >= ASK_EVERY);
    let mut fresh = None;
    if ask {
        st.asked = Some(Instant::now());
        fresh = colls.iter().find_map(query);
        if fresh.is_some() {
            st.last = fresh.map(|reading| (reading, crate::history::now_secs()));
        }
    }
    let Some(((level, charging), measured_at)) = st.last else { return }; // never answered
    drop(states);
    // A one-letter product string says nothing ("M" on the MIX87-III); use the model name then.
    let product = hid::product_string(first);
    let name = if product.trim().len() < 3 { fallback.to_string() } else { display_name(&product, fallback) };
    let base = DeviceStatus {
        key: format!("mchose:3837:{pid:04x}"),
        name,
        kind: DeviceKind::Keyboard,
        via: if cable { "USB cable".into() } else { "2.4 GHz receiver".into() },
        hw: Some((VID, pid)),
        grace_sec: 1800,
        ..Default::default()
    };
    // Asked now and no answer: keyboard off, asleep or busy (the app keeps the last level dimmed).
    let s = if ask && fresh.is_none() {
        DeviceStatus { connected: false, ..base }
    } else {
        DeviceStatus { percent: level, charging, measured_at: Some(measured_at), ..base }
    };
    if !lists(cable, s.connected, s.charging) {
        // Not a battery reading: claim the id so no fallback driver lists it either.
        ctx.claim(VID, pid);
        return;
    }
    ctx.add(s, VID, pid);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply(battery: u8) -> Vec<u8> {
        let mut r = vec![0u8; 64];
        r[..8].copy_from_slice(&[FLAG_REPLY, CMD_FUNC_CONFIG, 0x00, 0x00, READ_SIZE, 0x00, 0x00, 0x00]);
        r[PAYLOAD + 3] = 0x12; // some other func-config byte
        r[PAYLOAD + BATTERY] = battery;
        let sum = r[4..8].iter().chain(&r[PAYLOAD..PAYLOAD + READ_SIZE as usize]).fold(0u8, |a, &b| a.wrapping_add(b));
        r[3] = sum;
        r
    }

    #[test]
    fn request_frame() {
        assert_eq!(request(CMD_FUNC_CONFIG, 56), [0x00, 0x55, 0x05, 0x00, 56, 56, 0x00, 0x00, 0x00]);
    }

    #[test]
    fn replies() {
        assert_eq!(parse_func_config(&reply(85)), Some((85, false))); // the test G75 V2 on battery
        assert_eq!(parse_func_config(&reply(0x80 | 60)), Some((60, true)));
        let mut bad = reply(85);
        bad[3] ^= 1;
        assert_eq!(parse_func_config(&bad), None); // checksum
        let mut other = reply(85);
        other[1] = 0x01;
        assert_eq!(parse_func_config(&other), None);
        let mut req = reply(85);
        req[0] = FLAG_REQUEST; // our own request echoed
        assert_eq!(parse_func_config(&req), None);
        assert_eq!(parse_func_config(&reply(0x7F)), None); // 127 %
    }

    #[test]
    fn names() {
        assert_eq!(display_name("MCHOSE G75 V2 2.4G", "MCHOSE keyboard"), "MCHOSE G75 V2");
        assert_eq!(display_name("MCHOSE K99 V3 2.4G", "MCHOSE keyboard"), "MCHOSE K99 V3");
        assert_eq!(display_name("", "MCHOSE keyboard"), "MCHOSE keyboard");
    }

    #[test]
    fn wired_only_mix87_is_not_listed() {
        // The MIX87-III cable id answers 0x10 in the battery byte and never reports charging: it has
        // no battery, so it must not show a frozen 16 %.
        assert!(!lists(true, true, false));
        assert!(!lists(true, false, false));
        assert!(!lists(true, false, true));
        assert!(lists(true, true, true));
        // The shared 2.4 GHz receiver keeps its old behaviour (also while the keyboard sleeps).
        assert!(lists(false, true, false));
        assert!(lists(false, false, false));
    }

    #[test]
    fn wired_only_mix87_reply_is_not_a_reading() {
        // Captured from a MIX87-III wired keyboard (65-byte reply, report ID 0 already stripped):
        // the frame is a valid func-config answer, but byte 32 is the constant 0x10.
        let mut r = vec![0u8; 64];
        r[..8].copy_from_slice(&[0xAA, 0x05, 0x00, 0xFC, 0x38, 0x00, 0x00, 0x00]);
        r[8..40].copy_from_slice(&[
            0x50, 0x00, 0xAA, 0xBB, 0x01, 0x01, 0x00, 0x06, 0x06, 0x64, 0x02, 0x00, 0x01, 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00,
            0x02, 0x32, 0x02, 0x00, 0x01, 0xEE, 0x00, 0xF1,
        ]);
        r[40..].fill(0x10);
        assert_eq!(parse_func_config(&r), Some((16, false)));
        assert!(!lists(true, true, false));
    }
}
