import assert from 'node:assert/strict';
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { descriptionPayload } from '../support/description-payload.ts';
const root = process.argv[2];
const files = await readdir(root, {recursive: true});
assert(!files.some(path => path.split(/[/\\]/).at(-1) === 'description-executed'), 'User description was executed by Documenter');
const html = await readFile(join(root, 'docs/build/index.html'), 'utf8');
const block = html.match(/<p class="pkgfactory-description">([\s\S]*?)<\/p>/)?.[1];
assert(block, 'Rendered description paragraph is missing');
// Compare all displayed text, not just a few substrings. Decode exactly once,
// as a browser does, so user-supplied entity-looking text stays literal.
assert(!block.replaceAll('<br>', '').includes('<'), 'Description must not contain user HTML elements');
const text = block.replaceAll('<br>', '\n').replace(/&(amp|lt|gt|#\d+);/g, (_: string, entity: string) =>
  entity.startsWith('#') ? String.fromCodePoint(Number(entity.slice(1))) : ({amp: '&', lt: '<', gt: '>'} as Record<string, string>)[entity]);
assert.equal(text, descriptionPayload, 'Documenter must display the entire original description without extra backslashes');
assert(html.includes("Fast, simple. It's here."), 'Ordinary punctuation must appear unchanged');
assert(!html.includes('<script>alert(1)</script>'), 'User HTML must remain inert');
// Documenter's own header has a javascript:; disclosure button. Check the
// article containing generated/user content, not that built-in navigation.
const article = html.match(/<article\b(?=[^>]*\bid="documenter-page")[^>]*>([\s\S]*?)<\/article>/)?.[1];
assert(article, 'Documenter article is missing');
assert(!/<a\b[^>]*\bhref\s*=\s*["']\s*javascript:/i.test(article), 'Description must not create javascript links');
// docs/make.jl names the repository, so the link does not depend on the Git
// remote of the checkout that builds the docs (a fork, or PkgFactory.ts here).
const name = (await readFile(join(root, 'Project.toml'), 'utf8')).match(/^name = "(\w+)"$/m)?.[1];
assert(name, 'Package name is missing from Project.toml');
assert(html.includes(`<a class="docs-navbar-link" href="https://github.com/JuliaPackageFactory/${name}.jl" title="View the repository on GitHub">`),
  'Documenter must link to the generated repository');
console.log('Documenter rendered the adversarial description without executing it and linked to the generated repository.');
