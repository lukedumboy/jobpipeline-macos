#!/usr/bin/env node

// Creates a checked v2 copy of a v1 JobPipeline project. It never writes to
// the source directory: first a byte-preserving snapshot is made, then that
// snapshot is copied and only the copy's applications.jsonl is transformed.

"use strict";

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");

const REQUIRED_OLD_KEYS = [
  "id", "applied_date", "company", "role", "city", "source", "priority",
  "status", "stage", "last_updated", "next_follow_up", "salary", "contact", "notes",
];
const OLD_KEYS = new Set(REQUIRED_OLD_KEYS);
const OPTIONAL_OLD_STRING_KEYS = ["applied_date", "city", "source", "stage", "last_updated", "next_follow_up", "salary", "contact", "notes"];
const PRIORITIES = new Set(["high", "medium", "low", "watch"]);
const STATUSES = new Set(["applied", "active", "offer", "rejected", "paused", "withdrawn"]);

function usage() {
  return `Usage:
  node Tools/migrate-applications-v1-to-v2.js \\
    --source <v1-project> --backup <snapshot-directory> --output <v2-project> \\
    [--schema <application.schema.json>]`;
}

function parseArguments(argv) {
  const values = {};
  for (let index = 0; index < argv.length; index += 1) {
    const argument = argv[index];
    if (!["--source", "--backup", "--output", "--schema"].includes(argument)) {
      throw new Error(`Unknown argument: ${argument}\n${usage()}`);
    }
    const value = argv[index + 1];
    if (!value || value.startsWith("--")) throw new Error(`Missing value for ${argument}\n${usage()}`);
    values[argument.slice(2)] = path.resolve(value);
    index += 1;
  }
  for (const key of ["source", "backup", "output"]) {
    if (!values[key]) throw new Error(`Missing --${key}\n${usage()}`);
  }
  values.schema ??= path.resolve(__dirname, "../schema/application.schema.json");
  return values;
}

function projectPaths(root) {
  return {
    applications: path.join(root, "data", "applications.jsonl"),
    events: path.join(root, "data", "events.jsonl"),
    applicationSchema: path.join(root, "schema", "application.schema.json"),
    eventSchema: path.join(root, "schema", "event.schema.json"),
  };
}

function requireFile(file, label) {
  if (!fs.statSync(file, { throwIfNoEntry: false })?.isFile()) throw new Error(`Missing ${label}: ${file}`);
}

function sha256(file) {
  return crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
}

function isNullableString(value) {
  return value === null || typeof value === "string";
}

function isDateOnly(value) {
  if (value === null) return true;
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const [year, month, day] = value.split("-").map(Number);
  const date = new Date(Date.UTC(year, month - 1, day));
  return date.getUTCFullYear() === year && date.getUTCMonth() === month - 1 && date.getUTCDate() === day;
}

function readJSONL(file, label) {
  const contents = fs.readFileSync(file, "utf8");
  if (!contents.endsWith("\n")) throw new Error(`${label} must end with a newline.`);
  return contents.slice(0, -1).split("\n").map((line, offset) => {
    if (!line.trim()) throw new Error(`${label} has an empty line at ${offset + 1}.`);
    try {
      return JSON.parse(line);
    } catch (error) {
      throw new Error(`${label} line ${offset + 1} is not valid JSON: ${error.message}`);
    }
  });
}

function validateOldApplication(record, line) {
  if (!record || Array.isArray(record) || typeof record !== "object") throw new Error(`applications.jsonl line ${line}: expected an object.`);
  const unknown = Object.keys(record).filter((key) => !OLD_KEYS.has(key));
  const missing = REQUIRED_OLD_KEYS.filter((key) => !Object.hasOwn(record, key));
  if (unknown.length || missing.length) {
    throw new Error(`applications.jsonl line ${line}: unmapped fields [${unknown.join(", ") || "none"}], missing expected fields [${missing.join(", ") || "none"}].`);
  }
  if (typeof record.id !== "string" || !/^app_[0-9]+$/.test(record.id)) throw new Error(`applications.jsonl line ${line}: invalid id.`);
  for (const key of ["company", "role"]) {
    if (typeof record[key] !== "string" || !record[key].trim()) throw new Error(`applications.jsonl line ${line}: ${key} must be a non-empty string.`);
  }
  for (const key of OPTIONAL_OLD_STRING_KEYS) {
    if (!isNullableString(record[key])) throw new Error(`applications.jsonl line ${line}: ${key} must be string or null.`);
  }
  for (const key of ["applied_date", "last_updated", "next_follow_up"]) {
    if (!isDateOnly(record[key])) throw new Error(`applications.jsonl line ${line}: ${key} must be YYYY-MM-DD or null.`);
  }
  if (!PRIORITIES.has(record.priority)) throw new Error(`applications.jsonl line ${line}: unsupported priority ${JSON.stringify(record.priority)}.`);
  if (!STATUSES.has(record.status)) throw new Error(`applications.jsonl line ${line}: unsupported status ${JSON.stringify(record.status)}.`);
}

function missingFields(old) {
  const fields = [
    ["job.salary_text", old.salary], ["job.location_text", old.city],
    ["job.experience_text", null], ["job.education_text", null], ["job.description", null], ["job.page_tags", null],
    ["company.short_name", null], ["company.size_text", null], ["company.industry_text", null], ["company.financing_text", null],
    ["recruiter.name", null], ["recruiter.title", null], ["recruiter.company_text", null],
    ["workplace.address_text", null], ["metadata.source_url", null], ["metadata.extracted_at", null], ["metadata.schema_version", null],
  ];
  return fields.filter(([, value]) => value === null).map(([field]) => field);
}

function migrateApplication(old) {
  return {
    schema_version: "2.0",
    id: old.id,
    posting_origin: "legacy_import",
    posting: {
      job: {
        title: old.role,
        salary_text: old.salary,
        location_text: old.city,
        experience_text: null,
        education_text: null,
        description: null,
        page_tags: null,
      },
      company: { name: old.company, short_name: null, size_text: null, industry_text: null, financing_text: null },
      recruiter: { name: null, title: null, company_text: null },
      workplace: { address_text: null },
      metadata: {
        source_url: null,
        extracted_at: null,
        status: null,
        schema_version: null,
        missing_fields: missingFields(old),
        errors: [],
      },
    },
    assessment: { rating: null, notes: old.notes },
    tracking: {
      status: old.status,
      stage: old.stage,
      priority: old.priority,
      applied_date: old.applied_date,
      last_updated: old.last_updated,
      next_follow_up: old.next_follow_up,
      contact_text: old.contact,
      source_text: old.source,
    },
  };
}

function validateV2Application(record, line) {
  const fail = (message) => { throw new Error(`v2 applications.jsonl line ${line}: ${message}`); };
  if (!record || Array.isArray(record) || typeof record !== "object") fail("expected object");
  if (record.schema_version !== "2.0" || typeof record.id !== "string" || !/^app_[0-9]+$/.test(record.id)) fail("invalid schema_version or id");
  if (record.posting_origin !== "legacy_import") fail("invalid posting_origin");
  const { posting, assessment, tracking } = record;
  if (!posting || !assessment || !tracking) fail("missing v2 group");
  const nullable = (object, keys, prefix) => keys.forEach((key) => { if (!Object.hasOwn(object, key) || !isNullableString(object[key])) fail(`${prefix}.${key} must be string or null`); });
  nullable(posting.job, ["title", "salary_text", "location_text", "experience_text", "education_text", "description"], "posting.job");
  if (!(posting.job.page_tags === null || (Array.isArray(posting.job.page_tags) && posting.job.page_tags.every((tag) => typeof tag === "string")))) fail("posting.job.page_tags invalid");
  nullable(posting.company, ["name", "short_name", "size_text", "industry_text", "financing_text"], "posting.company");
  nullable(posting.recruiter, ["name", "title", "company_text"], "posting.recruiter");
  nullable(posting.workplace, ["address_text"], "posting.workplace");
  nullable(posting.metadata, ["source_url", "extracted_at", "schema_version"], "posting.metadata");
  const validMetadataStatus = record.posting_origin === "legacy_import"
    ? posting.metadata.status === null
    : new Set(["success", "partial", "blocked", "error"]).has(posting.metadata.status);
  if (!validMetadataStatus) fail("posting.metadata.status is invalid for posting_origin");
  if (!Array.isArray(posting.metadata.missing_fields) || !posting.metadata.missing_fields.every((value) => typeof value === "string")) fail("posting.metadata.missing_fields invalid");
  if (!Array.isArray(posting.metadata.errors) || !posting.metadata.errors.every((value) => typeof value === "string")) fail("posting.metadata.errors invalid");
  nullable(assessment, ["rating", "notes"], "assessment");
  if (!STATUSES.has(tracking.status) || !PRIORITIES.has(tracking.priority)) fail("tracking enum invalid");
  nullable(tracking, ["stage", "contact_text", "source_text"], "tracking");
  ["applied_date", "last_updated", "next_follow_up"].forEach((key) => { if (!isDateOnly(tracking[key])) fail(`tracking.${key} invalid`); });
}

function validateEvents(events, applicationIDs) {
  const ids = new Set();
  events.forEach((event, index) => {
    if (!event || typeof event !== "object" || typeof event.id !== "string" || ids.has(event.id)) throw new Error(`events.jsonl line ${index + 1}: invalid or duplicate event id.`);
    if (typeof event.application_id !== "string" || !applicationIDs.has(event.application_id)) throw new Error(`events.jsonl line ${index + 1}: unknown application_id.`);
    ids.add(event.id);
  });
  return ids;
}

function assertDistinctPaths(source, backup, output) {
  for (const candidate of [backup, output]) {
    if (candidate === source || candidate.startsWith(`${source}${path.sep}`) || source.startsWith(`${candidate}${path.sep}`)) {
      throw new Error("Source, backup, and output must be separate sibling directories.");
    }
  }
  if (backup === output) throw new Error("Backup and output paths must be different.");
}

function main() {
  const args = parseArguments(process.argv.slice(2));
  assertDistinctPaths(args.source, args.backup, args.output);
  if (!fs.statSync(args.source, { throwIfNoEntry: false })?.isDirectory()) throw new Error(`Source project does not exist: ${args.source}`);
  if (fs.existsSync(args.backup) || fs.existsSync(args.output)) throw new Error("Backup or output path already exists; refusing to overwrite either directory.");
  requireFile(args.schema, "canonical v2 application schema");
  JSON.parse(fs.readFileSync(args.schema, "utf8"));

  const source = projectPaths(args.source);
  for (const [label, file] of Object.entries(source)) requireFile(file, label);
  const sourceHashes = Object.fromEntries(Object.entries(source).map(([key, file]) => [key, sha256(file)]));
  const oldApplications = readJSONL(source.applications, "applications.jsonl");
  const events = readJSONL(source.events, "events.jsonl");
  oldApplications.forEach(validateOldApplication);
  const oldIDs = oldApplications.map((record) => record.id);
  if (new Set(oldIDs).size !== oldIDs.length) throw new Error("applications.jsonl contains duplicate Application IDs.");
  const eventIDs = validateEvents(events, new Set(oldIDs));

  fs.cpSync(args.source, args.backup, { recursive: true, errorOnExist: true, preserveTimestamps: true });
  const sourceAfterSnapshot = Object.fromEntries(Object.entries(source).map(([key, file]) => [key, sha256(file)]));
  if (JSON.stringify(sourceHashes) !== JSON.stringify(sourceAfterSnapshot)) {
    throw new Error("Source project changed during snapshot creation; migration stopped before creating a v2 copy.");
  }
  fs.cpSync(args.backup, args.output, { recursive: true, errorOnExist: true, preserveTimestamps: true });

  const output = projectPaths(args.output);
  const migrated = oldApplications.map(migrateApplication);
  migrated.forEach(validateV2Application);
  const migratedIDs = migrated.map((record) => record.id);
  if (migrated.length !== oldApplications.length || new Set(migratedIDs).size !== migratedIDs.length || migratedIDs.join("\n") !== oldIDs.join("\n")) {
    throw new Error("Application count or ordered ID set changed during migration.");
  }
  fs.writeFileSync(output.applications, `${migrated.map((record) => JSON.stringify(record)).join("\n")}\n`, "utf8");
  fs.copyFileSync(args.schema, output.applicationSchema);

  const outputEvents = readJSONL(output.events, "output events.jsonl");
  const outputEventIDs = validateEvents(outputEvents, new Set(migratedIDs));
  if (outputEvents.length !== events.length || outputEventIDs.size !== eventIDs.size || sha256(output.events) !== sha256(source.events)) {
    throw new Error("Events changed during migration; v2 copy is not marked successful.");
  }
  const report = {
    status: "success",
    source_project: args.source,
    snapshot_project: args.backup,
    migrated_project: args.output,
    applications: { source_count: oldApplications.length, migrated_count: migrated.length, ids_preserved: true },
    events: { count: events.length, ids_preserved: true, bytes_preserved: true },
    mapping: {
      "company → posting.company.name": true, "role → posting.job.title": true, "salary → posting.job.salary_text": true,
      "city → posting.job.location_text": true, "notes → assessment.notes": true, "source → tracking.source_text": true,
      "contact → tracking.contact_text": true, "status/stage/priority/dates → tracking": true,
    },
    source_file_hashes: sourceHashes,
  };
  fs.writeFileSync(path.join(args.output, "migration-report.json"), `${JSON.stringify(report, null, 2)}\n`, "utf8");
  console.log(JSON.stringify(report, null, 2));
}

try {
  main();
} catch (error) {
  console.error(`Migration failed: ${error.message}`);
  process.exitCode = 1;
}
