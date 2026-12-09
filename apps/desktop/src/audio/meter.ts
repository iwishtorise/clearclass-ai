/** Nível 0..1 (RMS escalado) para alimentar os medidores. */
export function readLevel(analyser: AnalyserNode, buffer: Float32Array): number {
  analyser.getFloatTimeDomainData(buffer as Parameters<AnalyserNode["getFloatTimeDomainData"]>[0]);
  let sum = 0;
  for (let i = 0; i < buffer.length; i += 1) {
    const v = buffer[i] ?? 0;
    sum += v * v;
  }
  const rms = Math.sqrt(sum / Math.max(1, buffer.length));
  return Math.min(1, rms * 3.2);
}
