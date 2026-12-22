// Authenticated audio playback and the RMS the mouth follows.
//
// One AudioContext for the page's lifetime (a browser caps how many may be
// created and they are expensive), one MediaElementSource + AnalyserNode per
// playback. A MediaElementSource can be created only ONCE per audio element,
// so every playback gets a fresh Audio element rather than reusing one.
//
// play() resolves with {status: "ended" | "error" | "stopped", error?}; the
// caller pairs that with the playback id it was given and reports it to the
// host. stop() resolves a pending playback as "stopped" - the host asked for
// it, so there is nothing to report.

let context = null;
let current = null;
// Bumped by every stop()/play() so an in-flight fetch from an older call can
// tell it has been superseded and never starts playing.
let generation = 0;

function getContext() {
  if (!context) {
    const Ctor = window.AudioContext || window.webkitAudioContext;
    context = new Ctor();
  }
  return context;
}

function cleanup(entry) {
  if (current === entry) current = null;
  try { entry.source.disconnect(); } catch (_) { /* already gone */ }
  try { entry.analyser.disconnect(); } catch (_) { /* already gone */ }
  try { entry.audio.pause(); } catch (_) { /* already gone */ }
  entry.audio.removeAttribute("src");
  try { entry.audio.load(); } catch (_) { /* already gone */ }
  if (entry.url) URL.revokeObjectURL(entry.url);
}

function finish(entry, result) {
  if (current !== entry) return;
  cleanup(entry);
  entry.resolve(result);
}

// Stop the current playback (if any) and resolve it as "stopped".
//
// `generation` is bumped even when nothing is playing: a play() that is still
// fetching has no entry in `current` yet, and this is what tells it it has
// been cancelled. Without the unconditional bump, a stop() during the fetch
// was lost and the audio started anyway.
export function stop() {
  generation += 1;
  const entry = current;
  if (!entry) return;
  cleanup(entry);
  entry.resolve({ status: "stopped" });
}

// The current time-domain RMS, 0 when nothing is playing. Read once per
// rendered frame; the mouth smoothing lives in pure.js so it can be tested.
export function rms() {
  const entry = current;
  if (!entry) return 0;
  entry.analyser.getFloatTimeDomainData(entry.buffer);
  let sum = 0;
  for (let i = 0; i < entry.buffer.length; i += 1) sum += entry.buffer[i] * entry.buffer[i];
  return Math.sqrt(sum / entry.buffer.length);
}

export async function play(path, token) {
  // Claim the audio: any earlier playback is stopped and any earlier in-flight
  // fetch is invalidated (stop() bumps `generation` unconditionally). With two
  // overlapping play() calls the loser resolves as "stopped" instead of
  // orphaning its promise and its audio element.
  stop();
  const mine = generation;
  const response = await fetch(path, {
    headers: token ? { Authorization: `Bearer ${token}` } : {},
  });
  if (!response.ok) throw new Error(`audio request failed: HTTP ${response.status}`);
  const blob = await response.blob();
  if (mine !== generation) return { status: "stopped" };

  const ctx = getContext();
  if (ctx.state === "suspended") {
    try { await ctx.resume(); } catch (_) { /* a gesture may still be missing */ }
  }
  // resume() can wait for a user gesture; a stop(), a newer play() or a
  // dispose() in the meantime must still win.
  if (mine !== generation) return { status: "stopped" };

  const url = URL.createObjectURL(blob);
  const audio = new Audio();
  audio.src = url;
  audio.preload = "auto";
  const source = ctx.createMediaElementSource(audio);
  const analyser = ctx.createAnalyser();
  analyser.fftSize = 1024;
  source.connect(analyser);
  analyser.connect(ctx.destination);

  const entry = {
    audio, source, analyser, url,
    buffer: new Float32Array(analyser.fftSize),
    resolve: null,
  };
  const done = new Promise((resolve) => { entry.resolve = resolve; });
  current = entry;

  audio.addEventListener("ended", () => finish(entry, { status: "ended" }));
  audio.addEventListener("error", () =>
    finish(entry, { status: "error", error: "the audio element failed to play" }));

  try {
    await audio.play();
  } catch (err) {
    finish(entry, { status: "error", error: String((err && err.message) || err) });
  }
  return done;
}

// Release the AudioContext. Called from the page's dispose, not per playback.
export function dispose() {
  stop();
  if (context) {
    const ctx = context;
    context = null;
    ctx.close().catch(() => {});
  }
}
