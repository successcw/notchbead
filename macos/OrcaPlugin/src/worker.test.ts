// Runs the worker as Orca would, recording what it tells NotchBead instead of telling it.
import { assert, mockHost, mountWorker, test } from 'orca/testing'
import type { OrcaWorkerApi } from 'orca/worker'
import { bridge, OPEN_WORKSPACE, openWorkspace } from './worker'

async function mount() {
  const said: string[] = []
  const worker = await mountWorker({
    default: (orca: OrcaWorkerApi) =>
      bridge(orca, { changed: () => said.push('changed'), seen: () => said.push('seen') })
  })
  return { worker, said, changes: () => said.filter((word) => word === 'changed').length }
}

const agent = (state: 'working' | 'blocked' | 'waiting' | 'done') => ({
  workspaceId: 'w1',
  paneKey: 'p1',
  state,
  receivedAt: 1
})

const context = (displayName: string, terminals: string[] = []) => ({
  context: { branch: 'main', displayName, terminals: terminals.map((id) => ({ id })) }
})

test('marks itself seen as soon as it starts', async () => {
  const { worker, said } = await mount()
  assert.equal(said[0], 'seen')
  await worker.deactivate()
})

test('tells NotchBead about every agent status change, marking itself seen each time', async () => {
  const { worker, said, changes } = await mount()
  const before = said.length
  await worker.emit('agent.status.changed', agent('working'))
  await worker.emit('agent.status.changed', agent('done'))
  assert.equal(changes(), 2)
  assert.deepEqual(said.slice(before), ['seen', 'changed', 'seen', 'changed'])
  await worker.deactivate()
})

test('tells NotchBead when the focused workspace changes, not when its terminals do', async () => {
  const { worker, changes } = await mount()
  // Orca first delivers the current context as the worker subscribes: that alone isn't a change.
  assert.equal(changes(), 0)
  await worker.emit('workspace.changed', context('alpha'))
  const before = changes()
  await worker.emit('workspace.changed', context('alpha', ['t1']))
  await worker.emit('workspace.changed', context('alpha', ['t1', 't2']))
  assert.equal(changes(), before)
  await worker.emit('workspace.changed', context('beta'))
  await worker.emit('workspace.changed', { context: null })
  assert.equal(changes(), before + 2)
  await worker.deactivate()
})

test('opens the workspace at the path NotchBead names, and nothing else', async () => {
  const host = mockHost({
    results: {
      'workspace.list': {
        workspaces: [
          { id: 'folder:room', kind: 'folder', name: 'Team', path: '/Users/me/bots/group-team', branch: null, hostId: null },
          { id: 'w2', kind: 'worktree', name: 'main', path: '/Users/me/Dev/app', branch: 'main', hostId: 'local' }
        ],
        truncated: false
      },
      'workspace.open': { opened: true }
    }
  })
  const worker = await mountWorker(
    { default: (orca: OrcaWorkerApi) => orca.panels.handle(OPEN_WORKSPACE, (input) => openWorkspace(orca, input)) },
    { host }
  )
  assert.deepEqual(await worker.request(OPEN_WORKSPACE, { path: '/Users/me/bots/group-team' }), { opened: true })
  assert.deepEqual(host.callsOf('workspace.open'), [{ workspaceId: 'folder:room' }])
  assert.deepEqual(await worker.request(OPEN_WORKSPACE, { path: '/nowhere' }), { opened: false })
  assert.deepEqual(await worker.request(OPEN_WORKSPACE, null), { opened: false })
  assert.equal(host.callsOf('workspace.open').length, 1)
  assert.deepEqual(host.refusals, [])
  await worker.deactivate()
})
