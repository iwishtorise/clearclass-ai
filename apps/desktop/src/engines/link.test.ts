import { describe, expect, test } from "bun:test";
import {
  AUDIO_HEADER_BYTES,
  decodeAudioPacket,
  encodeAudioPacket,
  isPhoneHello,
} from "../../../../shared/protocols/local-link";
import { JitterBuffer } from "../../../../shared/protocols/jitter";
import { isPrivateAddress, to16k } from "../../../../engines/local-asr/phone-link";

const FRAMES = 640; // 40 ms a 16 kHz
const packet = (value: number) => new Int16Array(FRAMES).fill(value);

describe("pacotes de áudio do link", () => {
  test("ida e volta preserva seq, timestamp e amostras", () => {
    const pcm = new Int16Array([0, 1, -1, 32767, -32768, 1234]);
    const encoded = encodeAudioPacket({ seq: 42, captureTsMs: 123_456, frames: pcm.length, flags: 0 }, pcm);
    expect(encoded.byteLength).toBe(AUDIO_HEADER_BYTES + pcm.length * 2);
    const decoded = decodeAudioPacket(encoded);
    expect(decoded).not.toBeNull();
    expect(decoded!.header).toEqual({ seq: 42, captureTsMs: 123_456, frames: pcm.length, flags: 0 });
    expect(Array.from(decoded!.pcm)).toEqual(Array.from(pcm));
  });

  test("recusa pacotes truncados ou sem amostras", () => {
    const encoded = encodeAudioPacket({ seq: 1, captureTsMs: 0, frames: 8, flags: 0 }, new Int16Array(8));
    expect(decodeAudioPacket(encoded.slice(0, 10))).toBeNull();
    expect(decodeAudioPacket(encoded.slice(0, encoded.byteLength - 2))).toBeNull();
    expect(decodeAudioPacket(new Uint8Array(AUDIO_HEADER_BYTES))).toBeNull();
  });

  test("valida o hello do iPhone", () => {
    const hello = {
      type: "hello",
      version: 2,
      role: "iphone",
      sessionId: "s1",
      token: "t",
      appVersion: "0.1.0",
      device: "iPhone",
      audio: { sampleRate: 16000, channels: 1, encoding: "pcm16" },
    };
    expect(isPhoneHello(hello)).toBe(true);
    expect(isPhoneHello({ ...hello, token: undefined })).toBe(false);
    expect(isPhoneHello({ ...hello, audio: { ...hello.audio, sampleRate: 44100 } })).toBe(false);
    expect(isPhoneHello({ ...hello, role: "mac" })).toBe(false);
  });
});

describe("buffer de jitter", () => {
  test("entrega em ordem imediata quando não há buracos", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000 });
    const first = buffer.push(0, packet(1), 0);
    expect(first.ready).toHaveLength(1);
    expect(first.lost).toBe(0);
    expect(buffer.queuedMs).toBe(0);
  });

  test("reordena pacotes que chegam trocados", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000, targetMs: 90 });
    buffer.push(0, packet(1), 0);
    const second = buffer.push(2, packet(3), 10);
    expect(second.ready).toHaveLength(0);
    const third = buffer.push(1, packet(2), 20);
    expect(third.ready.map((pcm) => pcm[0])).toEqual([2, 3]);
  });

  test("declara perda só depois do prazo e continua", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000, targetMs: 90 });
    buffer.push(0, packet(1), 0);
    buffer.push(2, packet(3), 1000);
    expect(buffer.tick(1050).ready).toHaveLength(0);
    const late = buffer.tick(1091);
    expect(late.lost).toBe(1);
    expect(late.ready.map((pcm) => pcm[0])).toEqual([3]);
    expect(buffer.stats().packetsLost).toBe(1);
  });

  test("conta duplicados e atrasados sem os emitir outra vez", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000, targetMs: 90 });
    buffer.push(0, packet(1), 0);
    buffer.push(0, packet(1), 5); // duplicado
    buffer.push(2, packet(3), 10);
    buffer.tick(200); // declara o 1 perdido e emite o 3
    buffer.push(1, packet(2), 300); // atrasado, já passou
    const stats = buffer.stats();
    expect(stats.packetsDuplicate).toBe(1);
    expect(stats.packetsLate).toBe(1);
  });

  test("limita o atraso: a fila nunca cresce sem controlo", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000, targetMs: 90, capacityMs: 240 });
    buffer.push(0, packet(1), 0);
    for (let seq = 2; seq < 80; seq += 2) buffer.push(seq, packet(seq), seq * 5);
    expect(buffer.queuedMs).toBeLessThanOrEqual(240);
    expect(buffer.stats().overflows).toBeGreaterThan(0);
    expect(buffer.stats().targetMs).toBe(90);
  });

  test("lossPercent coerente com recebidos e perdidos", () => {
    const buffer = new JitterBuffer({ sampleRate: 16000 });
    buffer.push(0, packet(1), 0);
    buffer.push(4, packet(4), 1000);
    buffer.tick(1200);
    const stats = buffer.stats();
    expect(stats.packetsLost).toBe(3);
    expect(stats.lossPercent).toBeCloseTo((3 / 5) * 100, 5);
  });
});

describe("reamostragem para 16 kHz", () => {
  test("48 kHz desce para 16 kHz com média", () => {
    const input = new Int16Array(4800).fill(0);
    for (let i = 0; i < input.length; i += 1) input[i] = i % 2 === 0 ? 300 : -300;
    const out = to16k(input, 48000);
    expect(out.length).toBe(1600);
    for (const sample of out) expect(Math.abs(sample)).toBeLessThanOrEqual(100);
  });

  test("16 kHz passa sem tocar", () => {
    const input = new Int16Array([1, 2, 3]);
    expect(to16k(input, 16000)).toBe(input);
  });

  test("só aceita endereços privados na rede local", () => {
    for (const address of ["192.168.1.20", "10.0.0.4", "172.16.3.9", "127.0.0.1", "fe80::1"]) {
      expect(isPrivateAddress(address)).toBe(true);
    }
    for (const address of ["8.8.8.8", "172.32.0.1", "2001:db8::1", "1.1.1.1"]) {
      expect(isPrivateAddress(address)).toBe(false);
    }
  });
});
