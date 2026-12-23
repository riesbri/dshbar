// Test-only HTTP wrapper around @deepseek-ai/dsh-llm-mock-server that re-emits
// its Messages SSE response events with a fixed gap. The stock mock sends all
// reasoning_success chunks in one synchronous burst, which the plugin's
// change-only writer coalesces before a record reaches disk; spacing the SSE
// events makes Thinking observable on every frontend. Never shipped.

import http from 'node:http'

export function startDelayedSseProxy(upstreamBaseUrl, delayMs = 60) {
  const upstream = new URL(upstreamBaseUrl)
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
  const server = http.createServer(async (req, res) => {
    try {
      const chunks = []
      for await (const chunk of req) chunks.push(chunk)
      const body = Buffer.concat(chunks)
      const forward = http.request({
        hostname: upstream.hostname,
        port: upstream.port,
        path: req.url,
        method: req.method,
        headers: { ...req.headers, host: upstream.host, 'content-length': String(body.length) },
      }, async (response) => {
        const parts = []
        for await (const chunk of response) parts.push(chunk)
        const text = Buffer.concat(parts).toString('utf8')
        const headers = { ...response.headers }
        delete headers['transfer-encoding']
        delete headers['content-length']
        delete headers.connection
        res.writeHead(response.statusCode ?? 502, headers)
        for (const event of text.split('\n\n')) {
          if (event.length === 0 || res.destroyed) continue
          res.write(`${event}\n\n`)
          await wait(delayMs)
        }
        if (!res.destroyed) res.end()
      })
      forward.on('error', (error) => {
        if (!res.headersSent) res.writeHead(502)
        res.end(String(error))
      })
      forward.end(body)
    } catch (error) {
      if (!res.headersSent) res.writeHead(502)
      res.end(String(error))
    }
  })
  return new Promise((resolve, reject) => {
    server.once('error', reject)
    server.listen(0, '127.0.0.1', () => {
      resolve({
        url: `http://127.0.0.1:${server.address().port}`,
        close: () => new Promise(done => {
          server.closeAllConnections?.()
          server.close(() => done())
        }),
      })
    })
  })
}
