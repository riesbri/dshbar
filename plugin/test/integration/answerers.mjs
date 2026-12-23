// Test-only stand-in for a human: answers approval and question requests after a
// delay so the blocking interaction is long enough to observe. Never shipped.
export const name = 'dshbar-test-answerers'

export function apply(ctx, config) {
  const delay = config?.delayMs ?? 1500
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
  ctx.on('approval/request', async () => {
    await wait(delay)
    return 'allowed-once'
  })
  ctx.on('user-questions/request', async (request) => {
    await wait(delay)
    return {
      answers: request.questions.map(question => ({ id: question.id, selected: [question.options?.[0]?.label ?? 'yes'] })),
    }
  })
}
