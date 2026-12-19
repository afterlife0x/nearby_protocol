// Run the browser-compiled endpoint in Node with Web Crypto, no sockets.
'use strict';
const readline = require('node:readline');
const path = require('node:path');
if (!globalThis.crypto?.subtle) throw Error('Use Node with Web Crypto support');
globalThis.self = globalThis;
globalThis.window = {crypto: globalThis.crypto, isSecureContext: true};
globalThis.registerInput = function (callback) {
  const lines = readline.createInterface({input: process.stdin, crlfDelay: Infinity});
  lines.on('line', callback);
};
globalThis.sendLine = line => process.stdout.write(line + '\n');
require(path.resolve(process.argv[2]));
