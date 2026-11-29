// Validates a GLB with the official Khronos glTF validator. Fails on any error.
const fs = require('fs');
const validator = require('gltf-validator');

const file = process.argv[2];
const data = new Uint8Array(fs.readFileSync(file));
validator.validateBytes(data, { maxIssues: 50 }).then((report) => {
  const { numErrors, numWarnings, messages } = report.issues;
  console.log(`${file}: ${numErrors} errors, ${numWarnings} warnings`);
  for (const m of messages) console.log(`  [${m.severity}] ${m.code} ${m.pointer || ''} ${m.message}`);
  const info = report.info || {};
  console.log(`  ${info.drawCallCount} draw calls, ${info.totalVertexCount} vertices, ${info.totalTriangleCount} triangles, ${info.materialCount} materials`);
  process.exit(numErrors > 0 ? 1 : 0);
}).catch((e) => {
  console.error(e);
  process.exit(1);
});
