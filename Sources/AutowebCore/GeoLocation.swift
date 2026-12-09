import Foundation

/// A geographic coordinate pair and accuracy radius (in meters) for CDP `Emulation.setGeolocationOverride`.
public struct GeoLocation: Codable, Equatable, Sendable {
    public static let defaultAccuracy: Double = 10

    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double

    public init(latitude: Double, longitude: Double, accuracy: Double = GeoLocation.defaultAccuracy) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }

    private enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case accuracy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        accuracy = try container.decodeIfPresent(Double.self, forKey: .accuracy) ?? Self.defaultAccuracy
    }

    /// Parses and validates latitude (`-90...90`), longitude (`-180...180`), and optional accuracy (`> 0`, default `10`).
    public static func parse(latitude: String, longitude: String, accuracy: String? = nil) throws -> GeoLocation {
        let latText = latitude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lat = Double(latText), lat.isFinite else {
            throw Failure("invalid latitude '\(latitude)': expected a finite number between -90 and 90")
        }
        guard (-90.0...90.0).contains(lat) else {
            throw Failure("latitude \(lat) out of range: must be between -90 and 90")
        }

        let lonText = longitude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lon = Double(lonText), lon.isFinite else {
            throw Failure("invalid longitude '\(longitude)': expected a finite number between -180 and 180")
        }
        guard (-180.0...180.0).contains(lon) else {
            throw Failure("longitude \(lon) out of range: must be between -180 and 180")
        }

        let acc: Double
        if let accuracy {
            let accText = accuracy.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Double(accText), parsed.isFinite else {
                throw Failure("invalid accuracy '\(accuracy)': expected a finite number greater than 0")
            }
            guard parsed > 0 else {
                throw Failure("accuracy \(parsed) out of range: must be greater than 0")
            }
            acc = parsed
        } else {
            acc = Self.defaultAccuracy
        }

        return GeoLocation(latitude: lat, longitude: lon, accuracy: acc)
    }

    /// Parameters for CDP `Emulation.setGeolocationOverride`.
    public func cdpParams() -> [String: Any] {
        [
            "latitude": latitude,
            "longitude": longitude,
            "accuracy": accuracy,
        ]
    }
}

extension GeoLocation {
    /// A page script that answers `navigator.geolocation` from `geo`, or passes calls to the real API when `geo` is nil.
    /// Running it again only changes the position, and live `watchPosition` callbacks get the new one.
    public static func shimScript(for geo: GeoLocation?) -> String {
        """
        (() => {
          const G = globalThis;
          const proto = G.Geolocation && G.Geolocation.prototype;
          if (proto && !G.__autowebSetGeo) {
            const real = { get: proto.getCurrentPosition, watch: proto.watchPosition, clear: proto.clearWatch };
            const watches = new Map();
            let nextID = 1000000;
            const position = (c) => {
              const coords = { latitude: c.latitude, longitude: c.longitude, accuracy: c.accuracy,
                               altitude: null, altitudeAccuracy: null, heading: null, speed: null };
              coords.toJSON = () => ({ latitude: c.latitude, longitude: c.longitude, accuracy: c.accuracy });
              const p = { coords, timestamp: Date.now() };
              p.toJSON = () => ({ coords: coords.toJSON(), timestamp: p.timestamp });
              return p;
            };
            const patch = (name, fn) => Object.defineProperty(proto, name, { configurable: true, writable: true, value: fn });
            patch('getCurrentPosition', function (ok, err, opts) {
              const c = G.__autowebGeo;
              if (!c) return real.get.call(this, ok, err, opts);
              setTimeout(() => ok(position(c)), 0);
            });
            patch('watchPosition', function (ok, err, opts) {
              const c = G.__autowebGeo;
              if (!c) return real.watch.call(this, ok, err, opts);
              const id = nextID++;
              watches.set(id, ok);
              setTimeout(() => ok(position(c)), 0);
              return id;
            });
            patch('clearWatch', function (id) {
              if (watches.delete(id)) return;
              return real.clear.call(this, id);
            });
            Object.defineProperty(G, '__autowebSetGeo', { configurable: true, value: (c) => {
              G.__autowebGeo = c;
              if (c) for (const ok of watches.values()) setTimeout(() => ok(position(c)), 0);
            } });
          }
          if (G.__autowebSetGeo) G.__autowebSetGeo(\(JSLiteral.encode(geo)));
        })();
        """
    }
}
