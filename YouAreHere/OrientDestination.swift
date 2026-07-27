import SwiftUI
import CoreLocation

/// An Orient destination: how the user typed it (that string is what the
/// bottom line shows — address, ///what3words, or "lat, lon") plus where it
/// resolved to. Persisted in UserDefaults so it survives launches.
struct OrientDestination {
    var label: String
    var latitude: Double
    var longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    static func load(_ defaults: UserDefaults = .standard) -> OrientDestination? {
        guard let label = defaults.string(forKey: SettingsKey.orientLabel),
              defaults.object(forKey: SettingsKey.orientLat) != nil,
              defaults.object(forKey: SettingsKey.orientLon) != nil else { return nil }
        return OrientDestination(label: label,
                                 latitude: defaults.double(forKey: SettingsKey.orientLat),
                                 longitude: defaults.double(forKey: SettingsKey.orientLon))
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(label, forKey: SettingsKey.orientLabel)
        defaults.set(latitude, forKey: SettingsKey.orientLat)
        defaults.set(longitude, forKey: SettingsKey.orientLon)
    }

    /// Great-circle initial bearing, degrees true [0, 360).
    static func bearing(from a: CLLocationCoordinate2D,
                        to b: CLLocationCoordinate2D) -> Double {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }
}

/// Turns whatever the user typed into coordinates. Format is auto-detected:
/// two numbers → lat/lon (parsed locally); three dot-joined words (optionally
/// ///-prefixed) → what3words (their API; needs the user's free key); anything
/// else → street address via Apple's geocoder.
enum OrientResolver {
    enum Failure: LocalizedError {
        case emptyInput, w3wKeyMissing, w3wUnreachable, geocodeFailed
        /// what3words' own diagnosis (InvalidKey / QuotaExceeded / BadWords…),
        /// surfaced verbatim so key problems don't masquerade as bad words.
        case w3w(String)

        var errorDescription: String? {
            switch self {
            case .emptyInput:     return "Enter a destination."
            case .w3wKeyMissing:  return "what3words input needs an API key (free at developer.what3words.com) — paste it below."
            case .w3wUnreachable: return "Couldn't reach what3words — check the connection."
            case .w3w(let message): return "what3words: \(message)"
            case .geocodeFailed:  return "Couldn't find that address."
            }
        }
    }

    static func resolve(_ raw: String, w3wKey: String) async throws -> OrientDestination {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { throw Failure.emptyInput }
        if let (lat, lon) = parseLatLon(input) {
            return OrientDestination(label: input, latitude: lat, longitude: lon)
        }
        if let words = parseW3W(input) {
            let key = w3wKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw Failure.w3wKeyMissing }
            return try await resolveW3W(words, key: key, label: input)
        }
        return try await resolveAddress(input)
    }

    private static func parseLatLon(_ s: String) -> (Double, Double)? {
        let parts = s.split(whereSeparator: { $0 == "," || $0 == " " }).filter { !$0.isEmpty }
        guard parts.count == 2,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return (lat, lon)
    }

    private static func parseW3W(_ s: String) -> String? {
        let body = s.hasPrefix("///") ? String(s.dropFirst(3)) : s
        let parts = body.split(separator: ".")
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isLetter) }) else { return nil }
        return parts.joined(separator: ".")
    }

    private static func resolveW3W(_ words: String, key: String,
                                   label: String) async throws -> OrientDestination {
        var comp = URLComponents(string: "https://api.what3words.com/v3/convert-to-coordinates")!
        comp.queryItems = [URLQueryItem(name: "words", value: words),
                           URLQueryItem(name: "key", value: key)]
        guard let url = comp.url else { throw Failure.w3w("bad request URL") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: req) else {
            throw Failure.w3wUnreachable
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200,
           let decoded = try? JSONDecoder().decode(W3WResponse.self, from: data) {
            return OrientDestination(label: label,
                                     latitude: decoded.coordinates.lat,
                                     longitude: decoded.coordinates.lng)
        }
        // Pass what3words' own diagnosis through (InvalidKey, QuotaExceeded,
        // BadWords, …) so the user can tell a key problem from bad words.
        if let apiError = try? JSONDecoder().decode(W3WErrorResponse.self, from: data) {
            throw Failure.w3w("\(apiError.error.code) — \(apiError.error.message)")
        }
        throw Failure.w3w("unexpected response (HTTP \(status))")
    }

    private struct W3WResponse: Decodable {
        struct Coordinates: Decodable { let lat: Double; let lng: Double }
        let coordinates: Coordinates
    }

    private struct W3WErrorResponse: Decodable {
        struct E: Decodable { let code: String; let message: String }
        let error: E
    }

    private static func resolveAddress(_ input: String) async throws -> OrientDestination {
        let placemarks = try? await CLGeocoder().geocodeAddressString(input)
        guard let location = placemarks?.first?.location else { throw Failure.geocodeFailed }
        return OrientDestination(label: input,
                                 latitude: location.coordinate.latitude,
                                 longitude: location.coordinate.longitude)
    }
}

/// The destination prompt, shown when Orient is selected without a destination
/// (and any time the bottom destination line is tapped).
struct OrientDestinationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.w3wApiKey) private var w3wKey = ""
    /// Called after a destination successfully resolves and saves.
    var onSet: () -> Void

    @State private var input = OrientDestination.load()?.label ?? ""
    @State private var errorText: String?
    @State private var resolving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination") {
                    TextField("Address, ///what.three.words, or lat, lon", text: $input)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundColor(.red)
                    }
                    Button(resolving ? "Resolving…" : "Set destination") { resolve() }
                        .disabled(resolving)
                    Text("Format is auto-detected. Addresses resolve through Apple; coordinates are parsed on-device.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Section("what3words") {
                    TextField("API key", text: $w3wKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text("Needed only for ///word.word.word input — there's no keyless what3words API. Free key at developer.what3words.com; the three words are sent to what3words to resolve.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Orient to…")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func resolve() {
        errorText = nil
        resolving = true
        Task {
            defer { resolving = false }
            do {
                let destination = try await OrientResolver.resolve(input, w3wKey: w3wKey)
                destination.save()
                onSet()
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
