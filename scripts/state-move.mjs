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
//   reserial <n>       Reads a state on stdin and prints it with serial <n>, and
//                      nothing else changed. Used to push each moved file one
//                      serial above its backend, and to put the source state
//                      back when the destination could not be written:
//                      `terraform state push` refuses a state whose serial is
//                      below the one in the backend.
//   same <file>        Reads a state on stdin and exits 0 when it holds what
//                      the state file <file> holds: the same lineage, outputs
//                      and resources, whatever the serial. `terraform state
//                      push` writes the serial after the file's, so the serial
//                      cannot say whether a push went through; the content can.
//                      Exits 1 otherwise.
//   pairs              Reads `<from>\t<to>` lines on stdin and prints them as a
//                      JSON array of { from, to }.
//   lines              Reads lines on stdin and prints them as a JSON array of
//                      strings.
//   backend <file>     Prints an override file, as JSON, that replaces the
//                      backend of a copy of a state's folder with a local one
//                      reading <file>: the plan of the check runs over the
//                      moved state file and never opens the real backend.
//   verdict <plan>     Reads the JSON of a plan (`terraform show -json`) and
//                      prints one line per resource the plan changes:
//                      `<change>	<address>`, the change being create, delete,
//                      replace, update, or the actions joined with `+` for
//                      any other. Data sources read and resources with no
//                      change are left out. Prints nothing for a plan that
//                      changes nothing.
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

// Control characters, NUL included. Bash drops a NUL byte from what `$(...)`
// reads, so a value checked here with one (`.\0./`) would reach the engine
// without it (`../`), past every other check of this file.
const CONTROL = /[\u0000-\u001f\u007f]/;

// What `terraform state mv` takes as an address: no whitespace, no newline and
// no tab, which would break the lines this script prints.
function isAddress(value) {
	return (
		typeof value === 'string' &&
		value !== '' &&
		!/[\s]/.test(value) &&
		!CONTROL.test(value) &&
		!value.startsWith('-')
	);
}

// A folder of the GitOps repository, relative to its root: no absolute path,
// no `..`, no backslash. The engine joins it to the root and goes there.
function isFolder(value) {
	if (typeof value !== 'string' || value.trim() === '') return false;
	if (value.startsWith('/') || value.includes('\\') || /^[A-Za-z]:/.test(value)) return false;
	if (CONTROL.test(value)) return false;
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

// Only the serial changes, in the text itself: the rest of the state is written
// back byte for byte. Parsing and printing the whole state would round every
// number above 2^53 in its attributes, and the next plan would read that as a
// change to make in the cloud.
//
// The first `"serial"` of the text is the state's own, as Terraform writes the
// file (version, terraform_version, serial, lineage, then the rest). The result
// is checked against that: parsed again, it must differ from the state read
// only in the top-level serial, or nothing is printed.
function reserial(text, serial) {
	const n = Number(serial);
	if (!Number.isInteger(n) || n < 1) fail('Error: reserial needs a positive serial.');
	const state = readState(text);
	if (!state) fail('Error: there is no state to put back.');
	const match = /"serial"\s*:\s*(\d+)/.exec(text);
	if (!match || Number(match[1]) !== state.serial) {
		fail('Error: the serial of the state was not found where Terraform writes it.');
	}
	const out = `${text.slice(0, match.index)}"serial": ${n}${text.slice(match.index + match[0].length)}`;
	let back;
	try {
		back = JSON.parse(out);
	} catch {
		fail('Error: changing the serial did not leave a Terraform state.');
	}
	if (back.serial !== n || JSON.stringify({ ...back, serial: state.serial }) !== JSON.stringify(state)) {
		fail('Error: changing the serial changed something else in the state.');
	}
	return out;
}

function same(text, file) {
	const read = readState(text);
	let sent;
	try {
		sent = readState(fs.readFileSync(file, 'utf-8'));
	} catch {
		return false;
	}
	if (!read || !sent) return false;
	return (
		read.lineage === sent.lineage &&
		JSON.stringify(read.outputs ?? {}) === JSON.stringify(sent.outputs ?? {}) &&
		JSON.stringify(read.resources ?? []) === JSON.stringify(sent.resources ?? [])
	);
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

// A JSON override file: Terraform reads `*_override.tf.json` after the other
// files, and the `backend` block of an override replaces the one the code
// declares. JSON, so that JSON.stringify writes the path, whatever it holds.
function backend(file) {
	if (typeof file !== 'string' || file === '' || CONTROL.test(file)) fail('Error: backend needs a file.');
	return JSON.stringify({ terraform: { backend: { local: { path: file } } } }, null, 2) + '\n';
}

function changeOf(actions) {
	const joined = (Array.isArray(actions) ? actions.map(String) : []).join('+');
	if (joined === 'no-op' || joined === 'read' || joined === '') return null;
	if (joined === 'create' || joined === 'delete' || joined === 'update') return joined;
	if (joined === 'delete+create' || joined === 'create+delete') return 'replace';
	return joined;
}

function verdict(file) {
	let plan;
	try {
		plan = JSON.parse(fs.readFileSync(file, 'utf-8'));
	} catch {
		fail('Error: the plan of the check could not be read as JSON.');
	}
	if (!plan || typeof plan !== 'object' || !Array.isArray(plan.resource_changes ?? [])) {
		fail('Error: the plan of the check holds no list of resource changes.');
	}
	const out = [];
	for (const rc of plan.resource_changes ?? []) {
		if (rc?.mode === 'data') continue;
		const change = changeOf(rc?.change?.actions);
		if (!change) continue;
		const address = String(rc?.address ?? '');
		if (address === '' || /\s/.test(address) || CONTROL.test(address)) {
			fail('Error: the plan of the check names a resource with no usable address.');
		}
		out.push(`${change}\t${address}`);
	}
	return out.length ? out.join('\n') + '\n' : '';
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
	case 'same':
		process.exit(args[0] && same(stdin(), args[0]) ? 0 : 1);
		break;
	case 'pairs':
		process.stdout.write(pairs(stdin()));
		break;
	case 'lines':
		process.stdout.write(lines(stdin()));
		break;
	case 'backend':
		process.stdout.write(backend(args[0]));
		break;
	case 'verdict':
		process.stdout.write(verdict(args[0]));
		break;
	default:
		fail('state-move: usage: state-move.mjs spec <json> | head | reserial <n> | same <file> | pairs | lines | backend <file> | verdict <plan>');
}
