"use strict";

// 按需本机 Apple Vision OCR：只在「带截图 + 无选中文字 + 短指令/指代词」时触发。
// 完全离线，不外发截图；任何失败/超时/文件不存在都返回空串，绝不抛错阻塞发送。

const fs = require("node:fs");
const { spawnSync } = require("node:child_process");

const OCR_TIMEOUT_MS = 1200;
const MAX_OCR_CHARS = 450;
const DEFAULT_PYTHON = "/usr/bin/python3";

// 与 Eggbot replay_router_exp.py 的 DEICTIC_RE 完全一致。
const DEICTIC_RE = /(这个|这三家|这公司|这图|这公告|这题|这种题|这啥|上面|这家|这里|那个|那篇|这一节|这几节|装这个)/;

// 与 Eggbot ocr_image_cropped 一致：h>500 时裁掉顶部 10%（y=.10h,h=.85h），
// Accurate，zh-Hans/en-US，usesLanguageCorrection=False，取前 450 字，空格拼接。
const OCR_PYTHON_SCRIPT = `import sys
try:
    import Quartz
    import Vision
    from Foundation import NSURL
    p = sys.argv[1] if len(sys.argv) > 1 else ""
    url = NSURL.fileURLWithPath_(p)
    src = Quartz.CGImageSourceCreateWithURL(url, None)
    cg = Quartz.CGImageSourceCreateImageAtIndex(src, 0, None) if src else None
    if cg is None:
        sys.exit(0)
    w = Quartz.CGImageGetWidth(cg)
    h = Quartz.CGImageGetHeight(cg)
    if h > 500:
        crop_rect = Quartz.CGRectMake(0, int(h * 0.10), w, int(h * 0.85))
        cropped = Quartz.CGImageCreateWithImageInRect(cg, crop_rect)
        if cropped is not None:
            cg = cropped
    req = Vision.VNRecognizeTextRequest.alloc().init()
    req.setRecognitionLevel_(Vision.VNRequestTextRecognitionLevelAccurate)
    req.setRecognitionLanguages_(["zh-Hans", "en-US"])
    req.setUsesLanguageCorrection_(False)
    handler = Vision.VNImageRequestHandler.alloc().initWithCGImage_options_(cg, None)
    ok, _ = handler.performRequests_error_([req], None)
    texts = []
    if ok:
        for obs in req.results() or []:
            cands = obs.topCandidates_(1)
            if cands:
                texts.append(str(cands[0].string()))
    out = " ".join(texts)[:450]
    sys.stdout.write(out)
except Exception:
    pass
`;

function shouldUseOCR(input = {}, selectedArg, instructionArg) {
  if (typeof input !== "object" || input === null) {
    input = { hasImage: Boolean(input), selectedText: selectedArg, instruction: instructionArg };
  }
  const hasImage =
    input.hasImage != null
      ? Boolean(input.hasImage)
      : Boolean(input.image || input.imagePath || (Array.isArray(input.images) && input.images.length));
  const selectedRaw = input.selectedText != null ? input.selectedText : input.selected;
  const selected = String(selectedRaw == null ? "" : selectedRaw).trim();
  const instruction = String(input.instruction == null ? "" : input.instruction);
  if (!hasImage || selected) return false;
  // Python len() 按 Unicode 码点计数，这里用 Array.from 对齐中文/emoji。
  const len = Array.from(instruction).length;
  return len < 45 || DEICTIC_RE.test(instruction);
}

function cropRectForSize(width, height) {
  const w = Number(width);
  const h = Number(height);
  if (!Number.isFinite(w) || !Number.isFinite(h)) return null;
  if (h <= 500) return null;
  return { x: 0, y: Math.floor(h * 0.1), w, h: Math.floor(h * 0.85) };
}

function buildOCRArgs(imagePath) {
  return ["-c", OCR_PYTHON_SCRIPT, String(imagePath)];
}

function parseOCRStdout(stdout) {
  return String(stdout == null ? "" : stdout)
    .replace(/\r?\n/g, " ")
    .trim()
    .slice(0, MAX_OCR_CHARS);
}

function recognizeImage(imagePath, opts = {}) {
  if (imagePath && typeof imagePath === "object") {
    opts = { ...imagePath, ...opts };
    imagePath = imagePath.image || imagePath.path || imagePath.imagePath || "";
  }
  const file = String(imagePath == null ? "" : imagePath);
  if (!file) return "";
  try {
    if (!fs.existsSync(file) || !fs.statSync(file).isFile()) return "";
  } catch {
    return "";
  }
  const env = opts.env || process.env;
  const python = String(env.A2ORCA_PYTHON || DEFAULT_PYTHON).trim() || DEFAULT_PYTHON;
  const requested = Number(opts.timeoutMs);
  const timeout = Math.max(
    1,
    Math.floor(Number.isFinite(requested) && requested > 0 ? Math.min(requested, OCR_TIMEOUT_MS) : OCR_TIMEOUT_MS)
  );
  try {
    const run = spawnSync(python, buildOCRArgs(file), {
      encoding: "utf8",
      timeout,
      killSignal: "SIGKILL",
      maxBuffer: 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
      env,
    });
    if (!run || run.error || run.status !== 0) return "";
    return parseOCRStdout(run.stdout);
  } catch {
    return "";
  }
}

const extractOCR = recognizeImage;

module.exports = {
  shouldUseOCR,
  recognizeImage,
  extractOCR,
  cropRectForSize,
  buildOCRArgs,
  parseOCRStdout,
  DEICTIC_RE,
  OCR_PYTHON_SCRIPT,
  OCR_TIMEOUT_MS,
  MAX_OCR_CHARS,
  DEFAULT_PYTHON,
};
