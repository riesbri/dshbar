// Test-only helper shared by the Web and Desktop harnesses: dismiss the
// once-per-fresh-DSH_HOME preview notice, which can mount after the UI does.

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

export async function dismissPreviewNotice(cdp, { timeoutMs = 5000 } = {}) {
  const deadline = Date.now() + timeoutMs
  let clicked = false
  while (true) {
    try {
      clicked = await cdp.evaluate(`(() => {
        const button = [...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Continue')
        if (!button) return false
        button.click()
        return true
      })()`)
    } catch { clicked = false }
    if (clicked) break
    if (Date.now() >= deadline) break
    await sleep(50)
  }
  if (clicked) {
    const closeDeadline = Date.now() + 3000
    while (Date.now() < closeDeadline) {
      let closed = false
      try {
        closed = await cdp.evaluate(`(() => {
          const button = [...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Continue')
          return !button || !button.closest('[role="dialog"]')
        })()`)
      } catch { closed = false }
      if (closed) break
      await sleep(50)
    }
  }
  await sleep(100)
}
