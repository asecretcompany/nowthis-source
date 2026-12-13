import { readFileSync, writeFileSync } from 'node:fs';
import { parseArgs } from 'node:util';

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: { check: { type: 'boolean' } },
});
if (positionals.length !== 1) {
  console.error('Usage: node scripts/update-supported-languages.mjs <release catalog> [--check]');
  process.exit(1);
}

const catalog = JSON.parse(readFileSync(positionals[0], 'utf8'));
const languages = new Set([catalog.sourceLanguage]);

for (const entry of Object.values(catalog.strings)) {
  if (entry.extractionState === 'stale') continue;
  for (const language of Object.keys(entry.localizations ?? {})) {
    languages.add(language);
  }
}

const displayNames = new Intl.DisplayNames('en', { type: 'language', fallback: 'none' });
const names = [...languages].map(language => {
  const name = language === 'zh-Hant-HK' ? 'Traditional Chinese (Hong Kong)' : displayNames.of(language);
  if (!name) throw new Error(`No English display name for ${language}`);
  return name;
});
names.sort(new Intl.Collator('en').compare);
const list = new Intl.ListFormat('en').format(names)
  .replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
const pageURL = new URL('../index.html', import.meta.url);
const page = readFileSync(pageURL, 'utf8');
const languageList = /(<p id="app-languages">)[^<]*(<\/p>)/;

if (!languageList.test(page)) throw new Error('Missing app language paragraph in index.html');
const updatedPage = page.replace(languageList, (_, open, close) => `${open}${list}.${close}`);

if (values.check) {
  if (updatedPage !== page) {
    console.error('Run the updater on the release catalog without --check to refresh the app languages.');
    process.exitCode = 1;
  }
} else if (updatedPage !== page) {
  writeFileSync(pageURL, updatedPage);
}
