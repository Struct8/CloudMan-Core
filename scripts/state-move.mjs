#!/usr/bin/env node
// The parts of a move between two states that read JSON (`move_to_state` in
// pipeline.sh).
//
//   spec <json>        Checks the manifest's `state_rm.move_to` and prints the
//                      destination folder on the first line, then one line per
//                      move: `<from>\t<to>`.
//   head               Reads a state on stdin and prints `<serial> <lineage>`,
//                      or `empty` for a state never written (`terraform state
//                      pull` prints nothing for one).
//   reserial <n>       Reads a state on stdin and prints it with serial <n>.
//                      Used only to put the source state back when the
//                      destination could not be written: `terraform state push`
//                      refuses a state whose serial is not above the one in the
//                      backend.
//   pairs              Reads `<from>\t<to>` lines on stdin and prints them as a
//                      JSON array of { from, to }.
//   lines              Reads lines on stdin and prints them as a JSON array of
//                      strings.
//
// `head` and `reserial` read a whole state, attribute values included. Only
// `reserial` prints them, and only into a file on the runner that pipeline.sh
// pushes and deletes. Nothing here goes to the published result.

import fs from 'node:fs';

const [command, ...args] = process.argv.slice(2);

function fail(message) {
	process.stderr.write(`${message}\n`);
	process.exit(1);
}

function stdin() {
	return fs.readFileSync(0, 'utf-8');
}

// What `terraform state mv` takes as an address: no whitespace, no newline and
// no tab, which would break the lines this script prints.
function isAddress(value) {
	return typeof value === 'string' && value !== '' && !/[\s]/.test(value) && !value.startsWith('-');
}

// A folder of the GitOps repository, relative to its root: no absolute path,
// no `..`, no backslash. The engine joins it to the root and goes there.
function isFolder(value) {
	if (typeof value !== 'string' || value.trim() === '') return false;
	if (value.startsWith('/') || value.includes('\\') || /^[A-Za-z]:/.test(value)) return false;
	if (/[\n\r\t]/.test(value)) return false;
	return value.split('/').every((part) => part !== '..');
}

function spec(raw) {
	let move;
	try {
		move = JSON.parse(raw ?? '');
	} catch {
		fail('Error: the move to another state is not valid JSON.');
	}
	if (!move || typeof move !== 'object' || Array.isArray(move)) {
		fail('Error: the move to another state has to be an object with `path` and `moves`.');
	}
	const folder = typeof move.path === 'string' ? move.path.replace(/^\.\//, '').replace(/\/+$/, '') : '';
	if (!isFolder(folder) || folder === '.') {
		fail('Error: the destination state of the move has no valid folder (`path`).');
	}
	if (!Array.isArray(move.moves) || move.moves.length === 0) {
		fail('Error: the move to another state names no resource (`moves`).');
	}
	const froms = new Set();
	const tos = new Set();
	const lines = [folder];
	for (const entry of move.moves) {
		const from = entry?.from;
		const to = entry?.to;
		if (!isAddress(from) || !isAddress(to)) {
			fail(`Error: a move names an address that is not one: ${JSON.stringify(entry)}`);
		}
		if (froms.has(from)) fail(`Error: the move names ${from} twice.`);
		if (tos.has(to)) fail(`Error: the move sends two resources to ${to}.`);
		froms.add(from);
		tos.add(to);
		lines.push(`${from}\t${to}`);
	}
	return lines.join('\n') + '\n';
}

function readState(text) {
	if (text.trim() === '') return null;
	let state;
	try {
		state = JSON.parse(text);
	} catch {
		fail('Error: what was read is not a Terraform state.');
	}
	if (!state || typeof state !== 'object' || typeof state.lineage !== 'string') {
		fail('Error: what was read is not a Terraform state.');
	}
	return state;
}

function head(text) {
	const state = readState(text);
	if (!state) return 'empty\n';
	return `${Number.isInteger(state.serial) ? state.serial : 0} ${state.lineage}\n`;
}

function reserial(text, serial) {
	const n = Number(serial);
	if (!Number.isInteger(n) || n < 1) fail('Error: reserial needs a positive serial.');
	const state = readState(text);
	if (!state) fail('Error: there is no state to put back.');
	return JSON.stringify({ ...state, serial: n }, null, 2) + '\n';
}

function pairs(text) {
	const out = [];
	for (const line of text.split('\n')) {
		if (line.trim() === '') continue;
		const [from, to] = line.split('\t');
		out.push({ from, to });
	}
	return JSON.stringify(out) + '\n';
}

function lines(text) {
	return JSON.stringify(text.split('\n').filter((line) => line.trim() !== '')) + '\n';
}

switch (command) {
	case 'spec':
		process.stdout.write(spec(args[0]));
		break;
	case 'head':
		process.stdout.write(head(stdin()));
		break;
	case 'reserial':
		process.stdout.write(reserial(stdin(), args[0]));
		break;
	case 'pairs':
		process.stdout.write(pairs(stdin()));
		break;
	case 'lines':
		process.stdout.write(lines(stdin()));
		break;
	default:
		fail('state-move: usage: state-move.mjs spec <json> | head | reserial <n> | pairs | lines');
}
