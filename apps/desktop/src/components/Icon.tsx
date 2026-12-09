type Name = "mic" | "test" | "headphones" | "wave" | "chart" | "settings" | "refresh" | "laptop" | "phone" | "trash" | "play" | "file" | "target" | "person" | "wifi";
const paths: Record<Name, string> = {
  mic: "M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0V5Zm-3 5v2a6 6 0 0 0 12 0v-2M12 18v4m-3 0h6",
  test: "M9 2h6m-5 0v7L3 21h18L14 9V2M7 15h10m-8 3h1m3-6h1",
  headphones: "M3 14v-3a9 9 0 0 1 18 0v3M3 12h4v9H3v-9Zm14 0h4v9h-4v-9Z",
  wave: "M2 10v4m4-7v10m4-14v18m4-14v10m4-7v4m4-3v2",
  chart: "M3 3v18h19M6 15l5-6 5 3 5-8",
  settings: "m9 3 1-2h4l1 2 3 2 2 1v4l-2 1v3l2 2-2 3-3-1-2 2h-4l-1-2-3-2-2-1v-4l2-1V8L3 6l2-3 3 1 1-1Zm3 5a4 4 0 1 0 0 8 4 4 0 0 0 0-8",
  refresh: "M4 10a8 8 0 0 1 14-5l2 3M20 3v5h-5M20 14a8 8 0 0 1-14 5l-2-3M4 21v-5h5",
  laptop: "M4 3h16v13H4V3ZM4 16l-2 4h20l-2-4M9 20h6",
  phone: "M7 2h10v20H7V2Zm4 17h2M10 2v2h4V2",
  trash: "M4 6h16M9 6V3h6v3M6 6l1 16h10l1-16M10 10v8m4-8v8",
  play: "m6 3 15 9-15 9V3Z",
  file: "M5 2h9l5 5v15H5V2Zm9 0v6h5M8 12h8m-8 4h8",
  target: "M12 2v4m0 12v4M2 12h4m12 0h4M12 4a8 8 0 1 0 0 16 8 8 0 0 0 0-16Zm0 4a4 4 0 1 0 0 8 4 4 0 0 0 0-8",
  person: "M8 5a4 4 0 1 0 8 0 4 4 0 0 0-8 0M3 22v-2a9 9 0 0 1 18 0v2",
  wifi: "M3 7a14 14 0 0 1 18 0M6 11a9 9 0 0 1 12 0m-9 4a4 4 0 0 1 6 0m-3 4v1",
};
export function Icon({ name, className = "" }: { name: Name; className?: string }) {
  return <svg className={"icon " + className} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={paths[name]} /></svg>;
}
