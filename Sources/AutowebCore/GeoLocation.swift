import Foundation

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
