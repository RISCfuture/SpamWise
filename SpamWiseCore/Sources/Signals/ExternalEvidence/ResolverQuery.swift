import CResolver
import Darwin
import Foundation
import Network
import Synchronization

/// In-process DNS A-record queries sent only to one explicitly configured IPv4 resolver.
enum ResolverQuery {
  private static let standardPort: UInt16 = 53
  private static let retransmissionInterval = Duration.seconds(2)
  private static let addressRecordBytes = 4
  private static let headerBytes = 12
  private static let maximumLabelBytes = 63
  private static let maximumNameBytes = 253
  private static let recursionDesired: [UInt8] = [0x01, 0x00]
  private static let responseFlag: UInt8 = 0x80
  private static let responseCodeMask: UInt8 = 0x0F
  private static let nameErrorCode: UInt8 = 3

  /// Parses a decimal dotted-quad IPv4 address, rejecting host names and shorthand forms.
  static func address(_ text: String) -> in_addr? {
    var address = in_addr()
    return unsafe inet_pton(AF_INET, text, &address) == 1 ? address : nil
  }

  /// Queries an absolute name without search domains; resolver and transport failures are `.failed`.
  static func addresses(
    of name: String,
    resolver: String,
    port: UInt16 = standardPort
  ) async -> SpamhausDomainLookup.DNSAnswer {
    let failed = SpamhausDomainLookup.DNSAnswer(status: .failed, addresses: [])
    let id = UInt16.random(in: .min ... .max)
    guard address(resolver) != nil, let host = IPv4Address(resolver),
      let port = NWEndpoint.Port(rawValue: port),
      let packet = packet(for: name, id: id),
      let response = await exchange(packet, host: host, port: port),
      let code = responseCode(of: response, id: id, name: name)
    else { return failed }
    switch code {
      case 0: return answer(Array(response), name: name)
      case nameErrorCode: return .init(status: .notFound, addresses: [])
      default: return failed
    }
  }

  /// A recursive A query for `name`, taken as absolute, or nil when it isn't a valid DNS name.
  private static func packet(for name: String, id: UInt16) -> Data? {
    let labels =
      name.hasSuffix(".")
      ? name.dropLast().split(separator: ".", omittingEmptySubsequences: false)
      : name.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty, name.utf8.count <= maximumNameBytes,
      labels.allSatisfy({ (1...maximumLabelBytes).contains($0.utf8.count) })
    else { return nil }
    var bytes = Data(
      [UInt8(id >> 8), UInt8(id & 0xFF)] + recursionDesired + [0, 1, 0, 0, 0, 0, 0, 0]
    )
    for label in labels {
      bytes.append(UInt8(label.utf8.count))
      bytes.append(contentsOf: label.utf8)
    }
    bytes.append(contentsOf: [0, 0, UInt8(ns_t_a.rawValue), 0, UInt8(ns_c_in.rawValue)])
    return bytes
  }

  /// The response code of a response to our query, or nil unless it is a response with our ID that echoes our question.
  private static func responseCode(of response: Data, id: UInt16, name: String) -> UInt8? {
    let bytes = [UInt8](response)
    guard bytes.count >= headerBytes, UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == id,
      bytes[2] & responseFlag != 0, UInt16(bytes[4]) << 8 | UInt16(bytes[5]) == 1,
      let echoed = questionName(in: bytes),
      echoed.caseInsensitiveCompare(name.hasSuffix(".") ? String(name.dropLast()) : name)
        == .orderedSame
    else { return nil }
    return bytes[3] & responseCodeMask
  }

  /// The dotted name of the first question, which a query never compresses.
  private static func questionName(in bytes: [UInt8]) -> String? {
    var labels: [String] = [], index = headerBytes
    while index < bytes.count, bytes[index] != 0 {
      let length = Int(bytes[index])
      guard length <= maximumLabelBytes, index + 1 + length <= bytes.count,
        let label = String(bytes: bytes[(index + 1)..<(index + 1 + length)], encoding: .utf8)
      else { return nil }
      labels.append(label)
      index += 1 + length
    }
    return index < bytes.count ? labels.joined(separator: ".") : nil
  }

  /// Sends `packet` as one UDP datagram and returns the first datagram back, or nil after the timeout or a transport failure.
  private static func exchange(_ packet: Data, host: IPv4Address, port: NWEndpoint.Port) async
    -> Data?
  {
    await withCheckedContinuation { continuation in
      let connection = NWConnection(host: .ipv4(host), port: port, using: .udp)
      let queue = DispatchQueue(label: "codes.tim.SpamWise.resolver")
      let finished = FirstUse()
      let finish: @Sendable (Data?) -> Void = { data in
        guard finished.claim() else { return }
        connection.cancel()
        continuation.resume(returning: data)
      }
      connection.stateUpdateHandler = { state in
        switch state {
          case .ready:
            connection.send(
              content: packet,
              completion: .contentProcessed { if $0 != nil { finish(nil) } }
            )
            connection.receiveMessage { data, _, _, error in finish(error == nil ? data : nil) }
          case .failed, .cancelled: finish(nil)
          default: break
        }
      }
      connection.start(queue: queue)
      queue.asyncAfter(deadline: .now() + .seconds(Int(retransmissionInterval / .seconds(1)))) {
        finish(nil)
      }
    }
  }

  private static func answer(_ response: [UInt8], name: String) -> SpamhausDomainLookup.DNSAnswer {
    var message = unsafe res_9_ns_msg()
    guard unsafe res_9_ns_initparse(response, Int32(response.count), &message) == 0 else {
      return .init(status: .failed, addresses: [])
    }
    var addresses: [String] = []
    for index in 0..<Int32(unsafe message._counts.1) {
      var record = unsafe res_9_ns_rr()
      guard unsafe res_9_ns_parserr(&message, ns_s_an, index, &record) == 0 else {
        return .init(status: .failed, addresses: [])
      }
      guard unsafe isAddress(record, for: name) else { continue }
      guard let text = unsafe presentation(of: record.rdata) else {
        return .init(status: .failed, addresses: [])
      }
      addresses.append(text)
    }
    return .init(status: .answered, addresses: addresses)
  }

  private static func isAddress(_ record: res_9_ns_rr, for name: String) -> Bool {
    let owner = unsafe withUnsafeBytes(of: record.name) {
      unsafe String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
    }
    guard let owner else { return false }
    return unsafe record.type == UInt16(ns_t_a.rawValue)
      && record.rr_class == UInt16(ns_c_in.rawValue)
      && Int(record.rdlength) == addressRecordBytes
      && owner.caseInsensitiveCompare(name) == .orderedSame
  }

  private static func presentation(of rdata: UnsafePointer<UInt8>?) -> String? {
    var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard unsafe inet_ntop(AF_INET, rdata, &text, socklen_t(text.count)) != nil else {
      return nil
    }
    return String(bytes: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
  }

  /// A flag that exactly one caller wins, so a continuation resumes once however many paths finish.
  private final class FirstUse: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
      claimed.withLock {
        defer { $0 = true }
        return !$0
      }
    }
  }
}
