// index2paste: receives the Index 01 ring's webhook (over Tailscale), transcribes the recording with Aqua's dictation
// API or on this Mac's GPU with cohere-metal, and pastes the text into whatever is focused, restoring the previous
// clipboard afterward.
// Index webhook protocol v1:
// https://github.com/coredevices/mobileapp/blob/main/experimental/src/commonMain/kotlin/coredevices/ring/external/indexwebhook/INDEX_WEBHOOK_API.md
import AppKit
import AVFoundation
// Engine isn't Sendable; it is only ever used on cohereQueue, one transcription at a time.
@preconcurrency import CohereMetal
import CryptoKit
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)

func env(_ name: String) -> String {
  guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
    print("missing env \(name)")
    exit(1)
  }
  return value
}

let signingSecret = env("WEBHOOK_SIGNING_SECRET")
let transcriber = ProcessInfo.processInfo.environment["TRANSCRIBER"] ?? "aqua"
if !["aqua", "cohere-metal"].contains(transcriber) {
  print("TRANSCRIBER must be aqua or cohere-metal, not \(transcriber)")
  exit(1)
}
let aquaKey = transcriber == "aqua" ? env("AQUA_API_KEY") : ""
/// Whether a transcript ending in "send it" presses Return after the paste. On unless `SEND_IT=false`.
let sendIt = ProcessInfo.processInfo.environment["SEND_IT"] != "false"
/// The cohere-metal model, loaded at startup only when it is the transcriber.
let cohere: Engine? = transcriber != "cohere-metal" ? nil : {
  do { return try Engine() } catch {
    print("cohere-metal: \(error) (make the model with cohere-metal's tools/export.py)")
    exit(1)
  }
}()
let port = NWEndpoint.Port(ProcessInfo.processInfo.environment["PORT"] ?? "8788")!

// MARK: HTTP

struct Request {
  var method: String
  var headers: [String: String]  // lowercased names
  var body: Data
}

struct Response {
  var status: Int
  var body: String
}

func serve(_ connection: NWConnection) {
  connection.start(queue: .global())
  var buffer = Data()
  func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { chunk, _, done, error in
      if let chunk { buffer.append(chunk) }
      if let request = parseRequest(buffer) {
        Task {
          let response = await handle(request)
          print("→ \(response.status) \(response.body)")
          let reason = [200: "OK", 401: "Unauthorized", 405: "Method Not Allowed", 411: "Length Required",
                        422: "Unprocessable Entity"][response.status] ?? "Bad Gateway"
          let body = Data(response.body.utf8)
          let head = "HTTP/1.1 \(response.status) \(reason)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
          connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
      } else if done || error != nil {
        connection.cancel()
      } else {
        receive()
      }
    }
  }
  receive()
}

/// A complete request once the headers and `Content-Length` bytes of body have arrived; nil while incomplete.
func parseRequest(_ data: Data) -> Request? {
  guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
  let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
  var headers: [String: String] = [:]
  for line in lines.dropFirst() {
    guard let colon = line.firstIndex(of: ":") else { continue }
    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
  }
  let method = String(lines[0].split(separator: " ").first ?? "")
  let length = Int(headers["content-length"] ?? "") ?? 0
  let body = data[end.upperBound...]
  if headers["content-length"] == nil && method == "POST" {
    return Request(method: method, headers: headers, body: Data())  // answered with 411
  }
  guard body.count >= length else { return nil }
  return Request(method: method, headers: headers, body: Data(body.prefix(length)))
}

// MARK: Index webhook

func json(_ object: [String: Any]) -> String {
  String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}

/// `X-Index-Signature`: hex HMAC-SHA256(secret, "v1\n" + timestamp + "\n" + delivery + "\n" + trigger + "\n"
/// + (test ? "1" : "0") + "\n" + raw body), with the timestamp within five minutes.
func verify(_ request: Request) -> String? {
  let h = request.headers
  guard h["x-index-webhook-version"] == "1" else { return "unsupported webhook version" }
  guard let signature = h["x-index-signature"], let mac = hexDecode(signature), mac.count == 32 else {
    return "missing signature"
  }
  guard let timestamp = h["x-index-timestamp"], let seconds = Double(timestamp),
        abs(Date().timeIntervalSince1970 - seconds) <= 300 else { return "timestamp outside the allowed window" }
  let test = h["x-index-test"] == "true" ? "1" : "0"
  let prefix = "v1\n\(timestamp)\n\(h["x-index-delivery"] ?? "")\n\(h["x-index-trigger"] ?? "")\n\(test)\n"
  let valid = HMAC<SHA256>.isValidAuthenticationCode(
    mac, authenticating: Data(prefix.utf8) + request.body, using: SymmetricKey(data: Data(signingSecret.utf8)))
  return valid ? nil : "signature does not match"
}

func hexDecode(_ hex: String) -> Data? {
  guard hex.count % 2 == 0 else { return nil }
  var data = Data()
  var index = hex.startIndex
  while index < hex.endIndex {
    let next = hex.index(index, offsetBy: 2)
    guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
    data.append(byte)
    index = next
  }
  return data
}

/// The multipart fields by name: `audio` (M4A), `test`, `recordedAt`.
func multipart(_ body: Data, contentType: String) -> [String: Data] {
  guard let range = contentType.range(of: "boundary=") else { return [:] }
  let boundary = Data(("--" + contentType[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))).utf8)
  var fields: [String: Data] = [:]
  var cursor = body.startIndex
  while let start = body.range(of: boundary, in: cursor..<body.endIndex) {
    guard let next = body.range(of: boundary, in: start.upperBound..<body.endIndex) else { break }
    let part = body[start.upperBound..<next.lowerBound]
    if let split = part.range(of: Data("\r\n\r\n".utf8)) {
      let head = String(decoding: part[..<split.lowerBound], as: UTF8.self)
      var content = part[split.upperBound...]
      if content.suffix(2) == Data("\r\n".utf8) { content = content.dropLast(2) }
      if let name = head.range(of: #"name="([^"]*)""#, options: .regularExpression) {
        fields[String(head[name].dropFirst(6).dropLast())] = Data(content)
      }
    }
    cursor = next.lowerBound
  }
  return fields
}

func handle(_ request: Request) async -> Response {
  let h = request.headers
  print("webhook trigger=\(h["x-index-trigger"] ?? "-") delivery=\(h["x-index-delivery"] ?? "-") bytes=\(request.body.count)")
  guard request.method == "POST" else { return Response(status: 405, body: json(["error": "method not allowed"])) }
  guard h["content-length"] != nil else { return Response(status: 411, body: json(["error": "content-length required"])) }
  if let error = verify(request) { return Response(status: 401, body: json(["error": error])) }

  let fields = multipart(request.body, contentType: h["content-type"] ?? "")
  if fields["test"].map({ String(decoding: $0, as: UTF8.self) }) == "true" {
    return Response(status: 200, body: json(["ok": true, "test": true]))
  }
  guard let audio = fields["audio"] else {
    return Response(status: 422, body: json(["error": "no audio field; set the webhook to send the recording"]))
  }

  // Nobody is there to receive the paste; the ring keeps its own list of what it sent.
  if let away = awayReason() {
    print("discarded: \(away)")
    return Response(status: 200, body: json(["ok": true, "discarded": away]))
  }

  let started = Date()
  let app = await MainActor.run { NSWorkspace.shared.frontmostApplication }
  do {
    let text = try await dictate(audio, app: app?.localizedName, bundleID: app?.bundleIdentifier)
    print("transcript (\(String(format: "%.1f", Date().timeIntervalSince(started)))s): \(text)")
    // Ending with "send it" presses Return after the paste, without pasting the phrase.
    let command = !sendIt ? nil : text.range(of: #"[\s,]*\bsend it[\s.!?]*$"#, options: [.regularExpression, .caseInsensitive])
    await MainActor.run {
      paste(command.map { String(text[..<$0.lowerBound]) } ?? text)
      if command != nil { pressReturn() }
    }
    return Response(status: 200, body: json(["ok": true, "characters": text.count]))
  } catch {
    // 502 makes the Index app retry.
    return Response(status: 502, body: json(["error": "\(error)"]))
  }
}

// MARK: Transcription

/// The recording (M4A) → text, by whichever transcriber `TRANSCRIBER` picked.
func dictate(_ audio: Data, app: String?, bundleID: String?) async throws -> String {
  guard let cohere else { return try await dictateAqua(audio, app: app, bundleID: bundleID) }
  let samples = try decode(audio)
  return try await withCheckedThrowingContinuation { done in
    cohereQueue.async { done.resume(with: Result { try cohere.transcribe(samples).text }) }
  }
}

// MARK: cohere-metal

/// An `Engine` runs one transcription at a time.
let cohereQueue = DispatchQueue(label: "cohere-metal")

/// Any audio macOS can read → 16 kHz mono float samples, as `Engine.transcribe` takes them.
func decode(_ audio: Data) throws -> [Float] {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
  try audio.write(to: url)
  defer { try? FileManager.default.removeItem(at: url) }
  let file = try AVAudioFile(forReading: url)
  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
  let converter = AVAudioConverter(from: file.processingFormat, to: target)!
  let capacity: AVAudioFrameCount = 1 << 16
  let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)!
  var samples: [Float] = []
  var finished = false
  var readError: Error?
  while true {
    let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    var error: NSError?
    let status = converter.convert(to: out, error: &error) { _, inputStatus in
      // Reading at the end of the file throws, so stop there; any other read error is a real failure.
      if !finished && file.framePosition < file.length {
        do { try file.read(into: input, frameCount: capacity) } catch {
          readError = error
          finished = true
        }
      } else {
        finished = true
      }
      if finished || input.frameLength == 0 {
        finished = true
        inputStatus.pointee = .endOfStream
        return nil
      }
      inputStatus.pointee = .haveData
      return input
    }
    if let readError { throw readError }
    if let error { throw error }
    samples += UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
    if status == .endOfStream || status == .error { return samples }
  }
}

// MARK: Aqua

struct AquaError: Error, CustomStringConvertible { var description: String }

/// Aqua's dictation API: one speaker's audio → cleaned-up, punctuated text, formatted for the focused app.
func dictateAqua(_ audio: Data, app: String?, bundleID: String?) async throws -> String {
  let boundary = UUID().uuidString
  var body = Data()
  func field(_ name: String, _ value: String) {
    body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
  }
  if let app { field("app", app) }
  if let bundleID { field("app_bundle_id", bundleID) }
  body += Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"recording.m4a\"\r\n"
    + "Content-Type: audio/mp4\r\n\r\n").utf8) + audio + Data("\r\n--\(boundary)--\r\n".utf8)

  var request = URLRequest(url: URL(string: "https://api.aquavoice.com/v1/dictations")!)
  request.httpMethod = "POST"
  request.timeoutInterval = 60
  request.setValue("Bearer \(aquaKey)", forHTTPHeaderField: "Authorization")
  request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
  let (data, response) = try await URLSession.shared.upload(for: request, from: body)
  let status = (response as? HTTPURLResponse)?.statusCode ?? 0
  guard status == 200, let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let text = result["text"] as? String else {
    throw AquaError(description: "aqua \(status): \(String(decoding: data.prefix(500), as: UTF8.self))")
  }
  return text
}

// MARK: Paste

/// Why a paste would land nowhere useful: the screen is locked, or the main display is asleep (lid closed without an
/// external display). A keystroke posted then is held until the Mac wakes. Nil when someone can be typing.
func awayReason() -> String? {
  let session = CGSessionCopyCurrentDictionary() as? [String: Any]
  if session?["CGSSessionScreenIsLocked"] as? Bool == true { return "screen locked" }
  if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return "display asleep" }
  return nil
}

/// Puts `text` on the clipboard, presses ⌘V, then puts back every item and type that was there before (unless
/// something else changed the clipboard in the meantime).
@MainActor func paste(_ text: String) {
  guard !text.isEmpty else { return }
  let board = NSPasteboard.general
  let saved = (board.pasteboardItems ?? []).map { item in
    item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
  }
  board.clearContents()
  board.setString(text, forType: .string)
  let ours = board.changeCount

  let source = CGEventSource(stateID: .combinedSessionState)
  for down in [true, false] {
    let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)  // kVK_ANSI_V
    event?.flags = .maskCommand
    event?.post(tap: .cghidEventTap)
  }

  DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
    guard board.changeCount == ours else { return }
    board.clearContents()
    board.writeObjects(saved.map { pairs in
      let item = NSPasteboardItem()
      for (type, data) in pairs { item.setData(data, forType: type) }
      return item
    })
  }
}

/// Presses Return, posted after any ⌘V so the target app handles it once the paste is in.
@MainActor func pressReturn() {
  let source = CGEventSource(stateID: .combinedSessionState)
  for down in [true, false] {
    let event = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: down)  // kVK_Return
    event?.flags = []
    event?.post(tap: .cghidEventTap)
  }
}

// MARK: Main

if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
  print("not trusted for Accessibility yet: allow index2paste in System Settings → Privacy & Security → Accessibility")
}

let listener = try NWListener(using: .tcp, on: port)
listener.newConnectionHandler = serve
listener.stateUpdateHandler = { print("listener \($0) on port \(port), transcribing with \(transcriber)") }
listener.start(queue: .global())
dispatchMain()
