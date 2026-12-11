#!/usr/bin/env node
//
// Refuses to apply code the diagram did not check.
//
// The code of a state the customer's agent writes goes straight to the branch,
// where anyone with access to the repository can change it too. The app sends,
// with an apply of such a state, the SHA-256 of every file of the code its last
// check accepted. Here, beside the files about to be applied, is where the two
// are compared: a check in the app alone would leave the time between the click
// and the checkout.
//
// Refused: a file that differs, one that is missing, and a Terraform file the
// check did not see. Another new file is not refused: no code the check read
// refers to it.
//
// Reads the map from stdin, `{ "main.tf": "<sha256>", ... }`. Prints the reason,
// starting at an `Error:` line, and exits 1 when the code is refused; exits 2
// when the map cannot be read.
//
// Usage:
//   node check-code-files.mjs <folder> < files.json

import path from 'node:path';
import { fileURLToPath } from 'node:url';
import fs from 'node:fs';
import { codeFilePaths, readCodeFiles } from './code-plan.mjs';

const TERRAFORM = /\.(tf|tf\.json|tfvars|tfvars\.json)$/;

/** What is not as the check saw it. */
export function differences(folder, expected) {
	const { hashes } = readCodeFiles(folder);
	const out = [];
	for (const [file, hash] of Object.entries(expected).sort(([a], [b]) => a.localeCompare(b))) {
		if (hashes[file] === undefined) out.push({ file, why: 'missing' });
		else if (hashes[file] !== hash) out.push({ file, why: 'changed' });
	}
	for (const file of codeFilePaths(folder)) {
		if (TERRAFORM.test(file) && expected[file] === undefined) out.push({ file, why: 'new' });
	}
	return out;
}

export function refusal(found) {
	return [
		'Error: this code was not checked',
		'',
		'The files below are not the ones the diagram checked. Import the code into the',
		'state again and apply after the check accepts it. Nothing ran.',
		'',
		...found.slice(0, 20).map((d) => `  ${d.file} (${d.why})`),
		...(found.length > 20 ? [`  and ${found.length - 20} more`] : [])
	].join('\n');
}

function main() {
	const folder = process.argv[2];
	let expected;
	try {
		expected = JSON.parse(fs.readFileSync(0, 'utf-8'));
	} catch {
		expected = null;
	}
	if (!folder || !expected || typeof expected !== 'object' || Array.isArray(expected) || !Object.keys(expected).length) {
		console.log('Error: the list of the files the diagram checked could not be read');
		process.exit(2);
	}
	const found = differences(folder, expected);
	if (found.length) {
		console.log(refusal(found));
		process.exit(1);
	}
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
