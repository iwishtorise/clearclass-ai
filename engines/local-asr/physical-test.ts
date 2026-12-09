import { mkdir, writeFile, readFile } from 'node:fs/promises';
import { join } from 'node:path';

let busy = false;
export async function physicalTest(request: Request, model: string, bin: string, vad: string): Promise<Response> {
  const origin = request.headers.get('origin');
  if (origin && !['http://127.0.0.1:5273', 'http://localhost:5273'].includes(origin)) return new Response('', { status: 403 });
  const headers = { 'Access-Control-Allow-Origin': origin ?? 'http://127.0.0.1:5273', 'Access-Control-Allow-Headers': 'Content-Type', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
  if (request.method === 'OPTIONS') return new Response(null, { headers });
  if (request.method !== 'POST' || busy) return Response.json({ message: 'Outro teste está a processar.' }, { status: 409, headers });
  busy = true;
  try {
    const bytes = new Uint8Array(await request.arrayBuffer());
    if (!bytes.length || bytes.length > 25_000_000) throw new Error('Gravação vazia ou demasiado longa.');
    const distance = new URL(request.url).searchParams.get('distance') ?? '30cm';
    if (!['30cm', '1.5m', '3m'].includes(distance)) throw new Error('Distância inválida.');
    const dir = join('/tmp', `clearclass-mac-${distance}-${Date.now()}`);
    await mkdir(dir);
    await writeFile(join(dir, 'original.webm'), bytes);
    const convert = Bun.spawn(['/usr/local/bin/ffmpeg', '-v', 'error', '-i', join(dir, 'original.webm'), '-ar', '16000', '-ac', '1', '-f', 's16le', join(dir, 'capture.pcm')], { stdout: 'ignore', stderr: 'pipe' });
    const conversionError = await new Response(convert.stderr).text();
    if (await convert.exited !== 0) throw new Error(conversionError);
    const proc = Bun.spawn([bin, '--model', model, '--vad-model', vad, '--threads', '4', '--profile', 'gain', '--from-file', join(dir, 'capture.pcm'), '--flush-wait-ms', '120000'], { env: { ...process.env, CC_ASR_DUMP: dir }, stdout: 'pipe', stderr: 'pipe' });
    const [output, log, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
    await writeFile(join(dir, 'events.jsonl'), output);
    await writeFile(join(dir, 'sidecar.log'), log);
    if (code !== 0) throw new Error('O reconhecimento falhou. A gravação foi preservada em ' + dir);
    const events = output.split('\n').filter(x => x.startsWith('{')).map(x => JSON.parse(x));
    if (!events.some(x => x.event === 'done')) throw new Error('O reconhecimento não terminou. Gravação preservada.');
    const finals = events.filter(x => x.event === 'final');
    const segments = await Promise.all(finals.map(async x => ({ ...x, diagnostic: JSON.parse(await readFile(join(dir, `utt-${x.seq}.json`), 'utf8')) })));
    const result = { text: finals.map(x => x.text).join(' '), segments, directory: dir, model };
    await writeFile(join(dir, 'result.json'), JSON.stringify(result, null, 2));
    return Response.json(result, { headers });
  } catch (error) { return Response.json({ message: String(error) }, { status: 500, headers }); }
  finally { busy = false; }
}
