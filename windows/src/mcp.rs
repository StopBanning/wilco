//! MCP over stdio (newline-delimited JSON-RPC): the tools look, do and use_app, with the same names, schemas and
//! wording as vd.swift (Mac words changed for Windows ones), so Claude Code and hear.py see the same server.

use crate::session::{Backend, Session};
use crate::words::steps_in_words;
use serde_json::{json, Value};
use std::io::{BufRead, Write};
use std::time::SystemTime;

pub fn step_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "press": {"anyOf": [{"type": "string"}, {"type": "array", "items": {"type": "string"}}],
                      "description": "The usual way to use a button, link, checkbox, tab or menu item: its exact label (\"Save\", \"7\", \"Go to page two\"), or its id (\"e14\") where a label repeats. A list presses several in order: [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]"},
            "type": {"type": "string", "description": "The field to put text in, by label or id (give text too)"},
            "text": {"type": "string", "description": "With type: what to put in that field. Alone: typed key by key wherever the keyboard is now (after a click on a box, in a dialog, a timecode)"},
            "key": {"type": "string", "description": "Any key or shortcut: return, tab, escape, space, backspace, del, arrows, pageup, home, f1-f12, letters, with ctrl/alt/shift: ctrl+t, ctrl+shift+t, alt+left (back), f5, f11. The Mac's words work too (cmd is Ctrl, cmd+[ is back, option+left is a word left). Close, quit, send and delete shortcuts (alt+f4, ctrl+w, ctrl+enter, shift+del) ask the person first; the Windows key is never pressed"},
            "click": {"type": "array", "items": {"type": "number"}, "description": "[x, y] in picture pixels. Last resort, only for something you can see in the picture that has no line in the element list. Never click a thing that has a label: press it"},
            "scroll": {"type": "string", "enum": ["down", "up"]},
            "menu": {"type": "string", "description": "A command from the app's menus by its name or path: \"Save As\", \"View > Zoom > Zoom In\", \"Format > Font\"; also a command in an open right-click menu. Many newer apps (browsers, Office) have no menu bar: press their menu button (\"More options\", \"Settings and more\") first, then use menu"},
            "window": {"type": "string", "enum": ["left", "right", "fill", "center", "next display", "full screen", "exit full screen", "minimize"], "description": "Move or size the app's window: half the screen, fill the screen, full screen (browsers, File Explorer and VLC; elsewhere use fill), or onto the next display (monitor)"},
            "right_click": {"description": "A label, id or [x, y] in picture pixels: opens its right-click menu and lists the commands; then choose one with menu"},
            "double_click": {"description": "A label, id or [x, y] in picture pixels"},
            "open": {"type": "string", "description": "A website (bbc.co.uk), a file or folder (~\\Documents\\report.pdf, C:\\Users\\...), or an app by name. Programs and scripts are never opened as files: open apps by name"},
            "volume": {"type": "string", "description": "up, down, mute, unmute, or 0-100"},
            "drag": {"type": "array", "items": {"type": "number"}, "description": "[x1, y1, x2, y2] in picture pixels: a real mouse drag inside the window. Only when no menu command does it"},
            "wait": {"type": "integer", "description": "milliseconds"}
        }
    })
}

pub fn tool_list(confirm_on: bool, any_app: bool) -> Value {
    let risky = if confirm_on {
        "Things that spend, send or delete wait for the person to say yes out loud; if they do not, the step is refused."
    } else {
        "Things that spend, send or delete are refused and need the person."
    };
    let mut tools = json!([
        {"name": "look",
         "description": "See the app the person shared: a picture of its window plus a list of its buttons, fields and text, each with an id. Use it when you have not seen this app yet, or when what you will press depends on what is on screen now.",
         "inputSchema": {"type": "object", "properties": {"app": {"type": "string", "description": "Optional: which shared app to look at (it is switched to first). Without it, the app last used."}}}},
        {"name": "do",
         "description": format!("Do one or more steps in the app, strictly in the order you list them, in ONE call. Put the whole sequence here instead of making several calls. Steps: {{\"press\": \"Save\"}}, or a list to press several in a row {{\"press\": [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]}}; {{\"type\": \"Search\", \"text\": \"...\"}} (no click needed first); {{\"text\": \"...\"}} (typed wherever the keyboard is); {{\"key\": \"ctrl+shift+t\"}} (any key or shortcut); {{\"menu\": \"View > Zoom In\"}}; {{\"window\": \"left\"}}; {{\"open\": \"bbc.co.uk\"}} (a website, file, folder or app); {{\"volume\": \"up\"}}; {{\"scroll\": \"down\"}}; {{\"right_click\": \"label\"}} (lists its menu); {{\"double_click\": \"label\"}}; {{\"wait\": 300}}; and, only for something that has no line in the list, {{\"click\": [x, y]}} or {{\"drag\": [x1, y1, x2, y2]}}. Name things by their exact label; it is looked up on the window as it is right now, so once you know an app's labels you can call do without looking first. Use an id (\"e14\") only where a label repeats. It stops at the first step that fails. The result shows the window as it is afterwards, so you rarely need to look again. Keys and clicks need the app's window in front. {risky}"),
         "inputSchema": {"type": "object", "properties": {
            "app": {"type": "string", "description": "Optional: a shared app to switch to first, so switching and the steps are one call (no use_app needed when you already know its labels)"},
            "steps": {"type": "array", "items": step_schema()}}, "required": ["steps"]}},
        {"name": "use_app",
         "description": if any_app { "Switch to any app on this PC by its name (it is opened if needed) and see it. Terminals and password managers are refused." } else { "Switch to another app the person shared (it is opened if needed) and see it. Only apps on the shared list work." },
         "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}}
    ]);
    // The whole list of a window's elements has to arrive: see vd.swift, "tools/list".
    for t in tools.as_array_mut().into_iter().flatten() {
        t["_meta"] = json!({"anthropic/maxResultSizeChars": 200_000});
    }
    tools
}

pub const SERVER_INSTRUCTIONS: &str = "You are the person's hands on their PC: anything they could do with a mouse and keyboard, you do for them in the apps they let you use. Look only when you need to see the window; once you know the labels, go straight to do, with ALL the steps in order in one call (give do the app's name to switch apps in the same call). Name things by their label. Never send two do calls at the same time. To open a website, use open with the address. If one way does not work, try another (a menu command, a shortcut, a click, a drag) and give up only after two or three real tries. Some steps wait for the person's own yes (anything that buys, sends, deletes, quits or closes). When the person says no or does not answer, or a tool says a thing is never allowed (password fields, terminals, password managers, the Windows key), stop and tell the person: never look for another way around those.";

pub fn base64(data: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        out.push(T[(n >> 18) as usize & 63] as char);
        out.push(T[(n >> 12) as usize & 63] as char);
        out.push(if c.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if c.len() > 2 { T[n as usize & 63] as char } else { '=' });
    }
    out
}

fn steps_of(a: &Value) -> Vec<Value> {
    match a.get("steps") {
        Some(Value::Array(s)) => s.clone(),
        // Some agents send the list as a JSON string.
        Some(Value::String(s)) => serde_json::from_str::<Vec<Value>>(s).unwrap_or_default(),
        _ => vec![],
    }
}

/// One tools/call: the content list and whether something in it didn't work (for the pill; the AI is told in words, see `handle`).
pub fn call<B: Backend>(s: &mut Session<B>, tool: &str, a: &Value, text_only: bool) -> (Vec<Value>, bool) {
    let mut content: Vec<Value> = vec![];
    let mut is_error = false;
    let add_look = |s: &mut Session<B>, prefix: &str, content: &mut Vec<Value>, is_error: &mut bool| match s.look() {
        Some((text, jpeg)) => {
            if let Some(j) = jpeg {
                content.push(json!({"type": "image", "data": base64(&j), "mimeType": "image/jpeg"}));
            }
            content.push(json!({"type": "text", "text": format!("{prefix}{text}")}));
        }
        None => {
            content.push(json!({"type": "text", "text": format!("{prefix}The app {} has no window open right now.", s.app_name())}));
            *is_error = true;
        }
    };
    let mid = if s.win.frame.w > 0.0 { Some([s.win.frame.x + s.win.frame.w / 2.0, s.win.frame.y + s.win.frame.h / 2.0]) } else { None };
    let mut note = json!({"state": "busy"});
    if tool == "use_app" {
        note["step"] = json!(format!("Switching to {}", a.get("name").and_then(Value::as_str).unwrap_or("app")));
    }
    if tool == "do" {
        note["step"] = json!(steps_in_words(&steps_of(a)));
    }
    if let Some(m) = mid {
        note["at"] = json!(m);
    }
    s.began = SystemTime::now();
    if s.sig.stopped() {
        return (vec![json!({"type": "text", "text": "The person said stop. Do nothing more; reply with just: Stopped."})], true);
    }
    s.sig.tell(note);
    let app_arg = a.get("app").and_then(Value::as_str).unwrap_or("").to_string();
    match tool {
        "look" => {
            if !app_arg.is_empty() && app_arg.to_lowercase() != s.app_name().to_lowercase() {
                if let Some(why) = s.use_app(&app_arg) {
                    content.push(json!({"type": "text", "text": why}));
                    is_error = true;
                }
            }
            if !is_error {
                add_look(s, "", &mut content, &mut is_error);
            }
        }
        "do" => {
            let steps = steps_of(a);
            if steps.is_empty() {
                content.push(json!({"type": "text", "text": "do needs a list of steps."}));
                is_error = true;
            } else if s.shared.is_empty() && app_arg.is_empty() {
                content.push(json!({"type": "text", "text": "Say which app: give do an app's name. Nothing was done."}));
                is_error = true;
            } else {
                let mut switched = true;
                if !app_arg.is_empty() && app_arg.to_lowercase() != s.app_name().to_lowercase() {
                    if let Some(why) = s.use_app(&app_arg) {
                        content.push(json!({"type": "text", "text": format!("{why} Nothing was done.")}));
                        is_error = true;
                        switched = false;
                    }
                }
                if switched {
                    let (report, good) = s.run(&steps);
                    if text_only {
                        if let Some((text, _)) = s.look() {
                            content.push(json!({"type": "text", "text": format!("{report}\n\nThe window now (call look for a picture):\n{text}")}));
                        }
                    } else {
                        add_look(s, &format!("{report}\n\nThe window now:\n"), &mut content, &mut is_error);
                    }
                    if !good {
                        is_error = true;
                    }
                }
            }
        }
        "use_app" => {
            let name = a.get("name").and_then(Value::as_str).unwrap_or("");
            if let Some(why) = s.use_app(name) {
                content.push(json!({"type": "text", "text": why}));
                is_error = true;
            } else {
                add_look(s, "", &mut content, &mut is_error);
            }
        }
        _ => {
            content.push(json!({"type": "text", "text": "Unknown tool."}));
            is_error = true;
        }
    }
    if tool != "look" {
        s.sig.tell(if is_error { json!({"stepfail": true}) } else { json!({"stepdone": true}) });
    }
    (content, is_error)
}

/// One JSON-RPC message in, the answer out (None for a notification).
pub fn handle<B: Backend>(s: &mut Session<B>, msg: &Value, text_only: bool) -> Option<Value> {
    let id = msg.get("id")?.clone();
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let ok = |result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result});
    Some(match method {
        "initialize" => ok(json!({
            "protocolVersion": params.get("protocolVersion").and_then(Value::as_str).unwrap_or("2025-06-18"),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "screen", "version": "0.3.0-windows"},
            "instructions": SERVER_INSTRUCTIONS})),
        "ping" => ok(json!({})),
        "tools/list" => ok(json!({"tools": tool_list(s.sig.confirm_on, s.any_app)})),
        "tools/call" => {
            let tool = params.get("name").and_then(Value::as_str).unwrap_or("").to_string();
            let a = params.get("arguments").cloned().unwrap_or(json!({}));
            // Never marked as an error: of a marked answer Claude Code keeps the first and the last 5,000 letters, so the middle of a longer
            // window was missing, and it writes what it said into a log of its own.
            let (content, _) = call(s, &tool, &a, text_only);
            ok(json!({"content": content}))
        }
        _ => json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": format!("Method not found: {method}")}}),
    })
}

pub fn serve<B: Backend>(s: &mut Session<B>, text_only: bool) {
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let Ok(msg) = serde_json::from_str::<Value>(&line) else { continue };
        if let Some(reply) = handle(s, &msg, text_only) {
            let _ = writeln!(out, "{reply}");
            let _ = out.flush();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::fake::*;
    use crate::session::Shared;
    use crate::signals::{temp, Signals};

    #[test]
    fn base64_matches() {
        assert_eq!(base64(b"Man"), "TWFu");
        assert_eq!(base64(b"Ma"), "TWE=");
        assert_eq!(base64(b"M"), "TQ==");
    }

    #[test]
    fn a_whole_conversation() {
        let mut f = Fake::default();
        f.apps = vec![(1, "Calculator".into(), "CalculatorApp.exe".into(), "ApplicationFrameWindow".into())];
        f.els = vec![el("button", "Seven", 10.0, 10.0), el("button", "Multiply by", 10.0, 50.0), el("button", "Equals", 10.0, 90.0)];
        let sig = Signals::new("", &temp("mcp"), None, 1.0, false);
        let mut s = Session::new(f, vec![Shared { name: "Calculator".into(), pid: Some(1), by_pid: false }], false, sig, None);
        s.fixed_settle = std::time::Duration::from_millis(1);
        let init = handle(&mut s, &json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}), false).unwrap();
        assert_eq!(init["result"]["serverInfo"]["name"], "screen");
        assert!(handle(&mut s, &json!({"jsonrpc": "2.0", "method": "notifications/initialized"}), false).is_none());
        let tools = handle(&mut s, &json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}), false).unwrap();
        let names: Vec<&str> = tools["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["look", "do", "use_app"]);
        assert!(tools["result"]["tools"].as_array().unwrap().iter().all(|t| t["_meta"]["anthropic/maxResultSizeChars"].as_i64() > Some(130_000)));
        let r = handle(&mut s, &json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "do", "arguments": {"steps": "[{\"press\": [\"Seven\", \"Multiply by\", \"Seven\", \"Equals\"]}]"}}}), false).unwrap();
        assert!(r["result"].get("isError").is_none(), "{r}");
        assert_eq!(r["result"]["content"][0]["type"], "image");
        assert!(r["result"]["content"][1]["text"].as_str().unwrap().contains("4. pressed \"Equals\""));
        assert_eq!(s.b.done.len(), 4);
        // A step that didn't work: told in words, with the window, and not marked.
        let r = handle(&mut s, &json!({"jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {"name": "do", "arguments": {"steps": [{"press": "Eight"}, {"press": "Equals"}]}}}), false).unwrap();
        let text = r["result"]["content"][1]["text"].as_str().unwrap();
        assert!(text.contains("nothing in the window is labelled \"Eight\"") && text.contains("were NOT done") && text.contains("Multiply by"), "{text}");
        assert!(r["result"].get("isError").is_none(), "{r}");
        assert_eq!(s.b.done.len(), 4);
    }
}
