import { describe, expect, test } from "bun:test";
import { SpeechQueue } from "./queue";

describe("SpeechQueue", () => {
  test("toca por ordem de chegada", () => {
    const queue = new SpeechQueue(3);
    expect(queue.enqueue("a", "primeira")).toBe(true);
    expect(queue.enqueue("b", "segunda")).toBe(true);
    expect(queue.dequeue()).toBe("primeira");
    expect(queue.dequeue()).toBe("segunda");
    expect(queue.dequeue()).toBeNull();
  });

  test("ignora segmentos repetidos", () => {
    const queue = new SpeechQueue(3);
    expect(queue.enqueue("a", "olá")).toBe(true);
    expect(queue.enqueue("a", "olá outra vez")).toBe(false);
    expect(queue.size).toBe(1);
  });

  test("descarta texto vazio", () => {
    const queue = new SpeechQueue(3);
    expect(queue.enqueue("a", "   ")).toBe(false);
  });

  test("não descarta frases quando a reprodução fica atrasada", () => {
    const queue = new SpeechQueue(2);
    queue.enqueue("a", "um");
    queue.enqueue("b", "dois");
    expect(queue.enqueue("c", "três")).toBe(true);
    expect(queue.size).toBe(3);
    expect(queue.droppedCount).toBe(0);
    expect(queue.dequeue()).toBe("um");
    expect(queue.dequeue()).toBe("dois");
    expect(queue.dequeue()).toBe("três");
  });

  test("clear esvazia a fila", () => {
    const queue = new SpeechQueue();
    queue.enqueue("a", "um");
    queue.clear();
    expect(queue.size).toBe(0);
    expect(queue.dequeue()).toBeNull();
  });

  test("clear inicia uma sessão nova sem colisão de ID", () => {
    const queue = new SpeechQueue();
    queue.enqueue("segment-1", "a primeira frase");
    queue.clear();
    expect(queue.enqueue("segment-1", "a repetição legítima")).toBe(true);
    expect(queue.dequeue()).toBe("a repetição legítima");
  });
});
