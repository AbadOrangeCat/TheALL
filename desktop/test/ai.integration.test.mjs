import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtemp, mkdir, readFile, writeFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { createHash, randomUUID } from 'node:crypto';
import os from 'node:os';
import path from 'node:path';
import { FileAttachments } from '../src/attachments.mjs';
import { AISession, resolveCLI } from '../src/ai.mjs';

async function until(predicate, timeout = 40_000) {
  const deadline = Date.now() + timeout;
  while (!await predicate()) {
    if (Date.now() > deadline) throw new Error('Offline CLI fixture timed out.');
    await new Promise(resolve => setTimeout(resolve, 30));
  }
}

// Opt-in only: installed provider CLIs, fake key, temporary config/history, and
// the repository's loopback-only API fixture. No real AI endpoint is contacted.
for (const provider of ['claude', 'openai']) {
  test(`installed ${provider} CLI: model switch, photo, file, steer and process restart preserve context`, {
    skip: process.env.THEALL_TEST_INSTALLED_CLIS !== '1', timeout: 180_000
  }, async t => {
    const root = await mkdtemp(path.join(os.tmpdir(), 'TheAll Windows CLI '));
    const binary = await resolveCLI(provider);
    // Native executables and the official Windows npm JS entry both use the
    // production discovery path; no .cmd wrapper is evaluated by a shell.
    const executable = binary.prefix[0] || binary.command;
    const fixture = process.env.THEALL_GATEWAY_FIXTURE || fileURLToPath(new URL('../../TheAllTests/Fixtures/ai_gateway.py', import.meta.url));
    const python = process.env.PYTHON || (process.platform === 'win32' ? 'python' : 'python3');
    const steeringFixture = path.join(root, 'gateway.py');
    await writeFile(steeringFixture, (await readFile(fixture, 'utf8')).replace("{'model': body.get('model'), 'count':", "{'steer_seen': 'THEALL_OFFLINE_STEER_MARKER' in json.dumps(body), 'model': body.get('model'), 'count':"));
    const server = spawn(python, [steeringFixture, root], { stdio: 'ignore', windowsHide: true, shell: false });
    let serverError;
    server.on('error', error => { serverError = error; });
    let session;
    t.after(async () => { await session?.close(); server.kill(); await rm(root, { recursive: true, force: true }); });
    let port;
    await until(async () => {
      if (serverError) throw serverError;
      try { port = await readFile(path.join(root, 'port'), 'utf8'); return true; } catch { return false; }
    }, 5000);
    const firstModel = provider === 'claude' ? 'claude-opus-5-5' : 'fixture-one';
    const secondModel = provider === 'claude' ? 'claude-sonnet-5-5' : 'fixture-two';
    const chat = { id: randomUUID(), provider, directory: root, model: firstModel, messages: [], conversationID: null };
    const connection = { executable, apiKey: 'fake-local-integration-key', baseURL: `http://127.0.0.1:${port}${provider === 'openai' ? '/v1' : ''}` };
    // Keep provider feature/telemetry settings out of the real user's directories.
    const env = { ...process.env, HOME: root, USERPROFILE: root, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1', DISABLE_AUTOUPDATER: '1',
      CLAUDE_CODE_EFFORT_LEVEL: '40', CLAUDE_CODE_EXTRA_BODY: '{"output_config":{"effort":40}}' };
    let capEffort = false;
    const options = { chat, connection, dataDir: root, env, timeout: 40_000,
      spawnImpl(command, args, settings) {
        if (provider === 'claude' && capEffort) {
          args = [...args]; const index = args.indexOf('--settings');
          args[index + 1] = JSON.stringify({ ...JSON.parse(args[index + 1]), maxEffortLevel: 'high' });
        }
        return spawn(command, args, settings);
      } };
    session = new AISession(options);
    await session.start(); assert.equal(session.isReady, true);
    const send = async input => {
      await session.send(input);
      await until(() => !session.isBusy);
      assert.equal(session.error, null);
      assert.equal(session.questions.length, 0, 'Tool operations must remain automatic.');
    };
    await send({ text: 'First local fixture question' });
    const conversationID = chat.conversationID; assert.ok(conversationID);
    await send({ text: 'Continue the same conversation', model: secondModel });
    assert.equal(chat.conversationID, conversationID);
    const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC', 'base64');
    const photo = path.join(root, 'fixture.png'); await writeFile(photo, png);
    await send({ text: 'Inspect this fixture image', images: [{ id: randomUUID(), path: photo, name: 'fixture.png', mimeType: 'image/png', width: 1, height: 1 }] });
    let requests = (await readFile(path.join(root, 'requests.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse);
    assert.equal(requests[0].model, firstModel); assert.equal(requests.at(-1).model, secondModel);
    assert.ok(requests.some(r => r.images.some(i => i.sha256 === createHash('sha256').update(png).digest('hex'))));
    const previousCount = requests.at(-1).count;
    await session.close(); session = new AISession({ ...options, chat: structuredClone(chat) });
    await session.start(); await send({ text: 'Continue after completely reopening the app' });
    assert.equal(session.chat.conversationID, conversationID);
    requests = (await readFile(path.join(root, 'requests.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse);
    assert.ok(requests.at(-1).count > previousCount);
    const attachments = new FileAttachments(root), fileBytes = Buffer.from('Local uploaded file 资料\n');
    const files = attachments.import([{ name: '资料 with spaces.txt', data: fileBytes.toString('base64') }]).files;
    await writeFile(path.join(root, 'check-attached-file.cjs'), `const fs=require('fs'); const bytes=fs.readFileSync(${JSON.stringify(attachments.path(files[0]))}); if(bytes.toString('base64')!==${JSON.stringify(fileBytes.toString('base64'))}) throw Error('Wrong attached bytes'); fs.writeFileSync('fixture-result.txt','passed'); console.log('attachment read passed');`);
    await writeFile(path.join(root, 'tool-command.txt'), 'node check-attached-file.cjs');
    await send({ text: 'Read the uploaded file using the local offline fixture tool', files });
    assert.deepEqual(session.chat.messages.filter(m => m.role === 'user').at(-1).files, files);
    assert.equal(await readFile(path.join(root, 'fixture-result.txt'), 'utf8'), 'passed');
    assert.equal(session.chat.messages.filter(m => m.role === 'user').length, 5);
    assert.equal(session.chat.messages.filter(m => m.role === 'assistant').length, 5);
    // Exercise the production session, not just raw protocol probes: an active
    // local tool gives both CLIs a real boundary at which to consume the steer.
    await rm(path.join(root, 'tool-requested'), { force: true });
    await writeFile(path.join(root, 'wait-for-steer.cjs'), "const fs=require('fs');fs.writeFileSync('steer-tool-started','1');setTimeout(()=>console.log('tool finished'),2500)");
    await writeFile(path.join(root, 'tool-command.txt'), 'node wait-for-steer.cjs');
    const completions = []; session.on('completed', e => completions.push(e));
    await session.send({ text: 'Start an offline task to adjust while running' });
    await until(async () => { try { await readFile(path.join(root, 'steer-tool-started')); return session.canSteer; } catch { return false; } });
    const taskToken = session.steerToken;
    await session.steer({ text: 'THEALL_OFFLINE_STEER_MARKER: use the uploaded context', files, steerToken: taskToken });
    assert.equal(session.steerToken, taskToken);
    await until(() => !session.isBusy);
    assert.equal(completions.length, 1); assert.equal(completions[0].id, taskToken);
    assert.equal(session.chat.messages.filter(m => m.isSteering).at(-1).text, 'THEALL_OFFLINE_STEER_MARKER: use the uploaded context');
    requests = (await readFile(path.join(root, 'requests.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse);
    assert(requests.some(r => r.steer_seen), 'A provider API request must actually contain the steering instruction');
    assert.equal(session.error, null);

    const effortModel = session.models.find(m => (provider !== 'claude' || m.id === firstModel) && m.reasoningEfforts?.includes('high') && m.reasoningEfforts?.includes('low') && m.defaultReasoningEffort !== 'high');
    assert(effortModel, 'Installed CLI must advertise an actual model with high/low effort');
    const recordedEffort = async () => (await readFile(path.join(root, 'requests.jsonl'), 'utf8')).trim().split('\n').map(JSON.parse).at(-1).effort;
    const transmittedEfforts = [];
    for (const reasoningEffort of [...effortModel.reasoningEfforts.filter(value => value !== 'low'), 'low']) {
      await send({ text: `Fixture ${reasoningEffort} effort`, model: effortModel.id, reasoningEffort });
      const actual = await recordedEffort();
      // Codex ultra is a client orchestration mode; this CLI uses xhigh for
      // its underlying model request. TheAll must still submit ultra to it.
      const expected = provider === 'openai' && reasoningEffort === 'ultra' ? 'xhigh' : reasoningEffort;
      assert.equal(actual, expected, `${provider} must apply the selected ${reasoningEffort} level`);
      const completed = session.chat.messages.at(-1);
      assert.equal(completed.reasoningEffort, reasoningEffort);
      assert.equal(completed.reasoningEffortVerified, provider === 'claude');
      transmittedEfforts.push({ selected: reasoningEffort, transmitted: actual });
    }
    await send({ text: 'Fixture default effort', model: effortModel.id, reasoningEffort: '' });
    const actualDefault = await recordedEffort();
    t.diagnostic(JSON.stringify({ provider, effortModel, transmittedEfforts, actualDefault }));
    if (provider === 'openai') assert.equal(actualDefault, effortModel.defaultReasoningEffort, 'Default must reset the previous explicit effort');
    else assert.notEqual(actualDefault, 'low', 'Default must clear the preceding low override');
    assert(session.chat.messages.at(-1).completedAt); assert(session.chat.messages.at(-1).durationMs >= 0);

    // Default selected but not yet sent must clear the previous override after
    // reopening the same conversation, on both backends.
    await send({ text: 'High before restart', model: effortModel.id, reasoningEffort: 'high' });
    session.chat.reasoningEffort = '';
    const restoredChat = structuredClone(session.chat);
    await session.close(); session = new AISession({ ...options, chat: restoredChat });
    await session.start(); await send({ text: 'Default after restart' });
    assert.equal(await recordedEffort(), actualDefault);

    if (provider === 'claude') {
      assert.equal(actualDefault, 'medium', 'Opus 5.5 Default must use its actual default');
      await session.close(); capEffort = true;
      session = new AISession({ ...options, chat: structuredClone(session.chat) });
      await session.start();
      const before = await readFile(path.join(root, 'requests.jsonl'), 'utf8');
      await assert.rejects(session.send({ text: 'Keep this draft', model: firstModel, reasoningEffort: 'xhigh' }), /applied high instead of xhigh/);
      assert.equal(await readFile(path.join(root, 'requests.jsonl'), 'utf8'), before, 'Clamped effort must reject before any user API request');
      await send({ text: 'Supported high after rejection', model: firstModel, reasoningEffort: 'high' });
      assert.equal(await recordedEffort(), 'high');
      t.diagnostic('Claude Opus 5.5: policy clamp rejected before submission; retry and Default after restart passed');
    }

  });
}

test('installed Gemini CLI sends the handed-off transcript to a loopback API and resumes it after reopening', {
  skip: !process.env.THEALL_TEST_GEMINI_CLI, timeout: 90000,
}, async t => {
  const {createServer} = await import('node:http');
  const root = await mkdtemp(path.join(os.tmpdir(), 'theall-gemini-integration-'));
  const workspace = path.join(root, 'workspace');
  await mkdir(workspace);
  const chatID = randomUUID(), files = new FileAttachments(root);
  const file = files.import([{name:'note.txt', data:Buffer.from('handed-over-file-contents').toString('base64')}]).files[0];
  const context = path.join(root, 'ChatContext', createHash('sha256').update(chatID).digest('hex'));
  const requests = [];
  let readFixture = false;
  const gateway = createServer(async (req, res) => {
    const body = []; for await (const chunk of req) body.push(chunk);
    if (req.url.includes('generateContent') || req.url.includes('streamGenerateContent')) {
      const request = JSON.parse(Buffer.concat(body).toString());
      requests.push(request);
      const streaming = req.url.includes('streamGenerateContent');
      let parts = [{text:'Local fixture answer'}];
      if (streaming && !readFixture && JSON.stringify(request.contents).includes('continue-fixture')) {
        readFixture = true;
        const readFile = request.tools?.flatMap(tool => tool.functionDeclarations || []).find(fn => fn.name === 'read_file');
        const fileArgument = (readFile?.parametersJsonSchema || readFile?.parameters)?.required?.[0] || 'file_path';
        parts = [path.basename(files.path(file)), 'transcript.jsonl'].map((name, i) => ({functionCall: {
          id:'fixture-read-' + i, name:'read_file', args:{[fileArgument]:path.join(context, name)}
        }}));
      }
      const response = {candidates: [{content: {role: 'model', parts}, finishReason: 'STOP'}]};
      res.writeHead(200, {'content-type': streaming ? 'text/event-stream' : 'application/json'});
      res.end(streaming ? 'data: ' + JSON.stringify(response) + '\n\n' : JSON.stringify(response));
    } else { res.writeHead(200, {'content-type':'application/json'}); res.end(JSON.stringify({totalTokens:32})); }
  });
  await new Promise(resolve => gateway.listen(0, '127.0.0.1', resolve));
  let session;
  t.after(async () => { await session?.close(); await new Promise(resolve => gateway.close(resolve)); await rm(root, {recursive:true, force:true}); });
  const chat = {id:chatID, directory:workspace, provider:'gemini', model:'gemini-2.5-flash',
    messages:[{id:randomUUID(), provider:'claude', role:'user', files:[file], text:'handoff-fixture-number-19'},
      {id:randomUUID(), provider:'claude', role:'assistant', text:'Long earlier answer. '.repeat(6000)}], needsContext:true};
  const options = {chat, dataDir:root, connection:{executable:process.env.THEALL_TEST_GEMINI_CLI,
    apiKey:'fake-loopback-only', baseURL:'http://127.0.0.1:' + gateway.address().port},
    env: {...process.env, HOME:root, USERPROFILE:root, GEMINI_TELEMETRY_ENABLED:'false'}};
  session = new AISession(options);
  async function send(text) {
    await session.start(); await session.send({text});
    await until(() => !session.isBusy, 30000);
    assert.equal(session.error, null);
    assert.equal(chat.messages.at(-1).text, 'Local fixture answer');
  }
  await send('continue-fixture');
  const savedID = chat.conversationID;
  const toolResults = requests.flatMap(r => r.contents.flatMap(c => c.parts.map(p => p.functionResponse).filter(Boolean)));
  assert.ok(toolResults.some(r => JSON.stringify(r).includes('handed-over-file-contents')), 'Gemini must read the previous provider’s file');
  assert.ok(toolResults.some(r => JSON.stringify(r).includes('handoff-fixture-number-19')), 'Gemini must read the full saved transcript');
  await session.close(); session = new AISession(options);
  await send('resume-fixture');
  assert.equal(chat.conversationID, savedID);
  assert.ok(requests.some(r => {
    const text = JSON.stringify(r.contents);
    return text.includes('resume-fixture') && text.includes('Local fixture answer') && text.includes('handoff-fixture-number-19');
  }));
});
