// Runs under the staged Node binary. Only writes into the new installation.
import fs from "node:fs";
import { execFileSync } from "node:child_process";
import { join, dirname } from "node:path";
import { createHash } from "node:crypto";
import { createGunzip } from "node:zlib";
import assert from "node:assert/strict";

const [, , archive, packed, data] = process.argv;
const disk = join(data, "alpine-dev-v2.ext4");
const engine = join(data, "uzu-0.7.13");
const model = "Qwen4-35B-A3B-M";
const text = join(engine, model);
const vision = join(engine, "vision", model);
const textSize = 30937916870;

async function sparseDisk() {
  const fd = fs.openSync(disk, "wx", 0o600);
  try {
    let pos = 0;
    const zeros = Buffer.alloc(65536);
    const gzip = createGunzip({ chunkSize: zeros.length });
    const input = fs.createReadStream(archive);
    input.on("error", (err) => gzip.destroy(err));
    for await (const chunk of input.pipe(gzip)) {
      if (!chunk.equals(zeros.subarray(0, chunk.length))) {
        assert.equal(fs.writeSync(fd, chunk, 0, chunk.length, pos), chunk.length);
      }
      pos += chunk.length;
    }
    assert.equal(pos, 8 * 2 ** 30);
    fs.ftruncateSync(fd, pos);
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
}

async function weights(folder, name) {
  const path = join(folder, "model.safetensors");
  const header = fs.readFileSync(join(engine, name + ".header"));
  assert(!fs.existsSync(path));
  execFileSync(join(dirname(process.argv[1]), "Fetch"), ["clone", packed, path]);
  const fd = fs.openSync(path, "r+");
  try {
    if (name === "vision") {
      // The larger vision header displaces two tensors into the reserved gap.
      const moved = Buffer.alloc(header.length - 720896);
      assert.equal(fs.readSync(fd, moved, 0, moved.length, 720896), moved.length);
      assert.equal(fs.writeSync(fd, moved, 0, moved.length, textSize), moved.length);
    } else {
      fs.ftruncateSync(fd, textSize);
    }
    assert.equal(fs.writeSync(fd, header, 0, header.length, 0), header.length);
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
  const hash = createHash("sha256");
  for await (const bytes of fs.createReadStream(path, { highWaterMark: 8 << 20 }))
    hash.update(bytes);
  assert.equal(hash.digest("hex"), fs.readFileSync(join(engine, name + ".sha"), "utf8"));
}

if (archive !== "-") await sparseDisk();
if (packed !== "-") {
  console.log("Проверка текстовой модели");
  await weights(text, "text");
  console.log("Проверка модели со зрением");
  await weights(vision, "vision");
  for (const part of ["encoding.json", "tokenizer.json", "speculator"])
    fs.symlinkSync(join("../..", model, part), join(vision, part));
}
