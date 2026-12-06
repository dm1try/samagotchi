// A TCP proxy in front of chi web, so a test can cut the page's open
// connections (its streams drop, as on a network blip or a phone app coming
// back) while chi web and the workers stay up. Moved here from the perf
// audit's frontend probe. Not pod_proxy.rb (an auth proxy: a cut there ends
// the sign-in) and not Playwright's setOffline (whether it drops an open
// EventSource is unverified).
//
//   const proxy = await startCutProxy(port); page.goto(`${proxy.baseURL}/`);
//   proxy.cut() → the number of connections cut; await proxy.close()
import net from "node:net";

export function startCutProxy(targetPort) {
  const pairs = new Set();
  const server = net.createServer((client) => {
    const upstream = net.connect(targetPort, "127.0.0.1");
    const pair = { client, upstream };
    pairs.add(pair);
    const drop = () => {
      pairs.delete(pair);
      client.destroy();
      upstream.destroy();
    };
    for (const s of [client, upstream]) {
      s.on("error", drop);
      s.on("close", drop);
    }
    client.pipe(upstream);
    upstream.pipe(client);
  });
  const cut = () => {
    const n = pairs.size;
    for (const p of [...pairs]) {
      p.client.destroy();
      p.upstream.destroy();
    }
    pairs.clear();
    return n;
  };
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => {
    const { port } = server.address();
    resolve({
      port, baseURL: `http://127.0.0.1:${port}`, cut,
      close: () => new Promise((done) => {
        cut();
        server.close(() => done());
      }),
    });
  }));
}
