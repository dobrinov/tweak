// Dev helper: watches the extension folder and calls onChange (debounced) when a file in it changes,
// so the bridge can tell the extension to reload itself.
import { watch } from "node:fs";

export function watchFolder(dir, onChange, delayMs = 250) {
  let timer = 0;
  const watcher = watch(dir, { recursive: true }, (_event, file) => {
    if (file && /(^|[\\/])\.|~$|\.swp$/.test(file)) return; // editor temp files
    clearTimeout(timer);
    timer = setTimeout(() => onChange(file), delayMs);
  });
  return { close: () => (clearTimeout(timer), watcher.close()) };
}
