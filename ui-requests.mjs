// Runs the report builder's own code from an opencost-ui checkout against a
// running OpenCost, and records every request it sends and every reply.
//
//   node ui-requests.mjs <ui checkout with node_modules> <OpenCost URL> <output folder>
//
// The filter names are not typed in here. The script picks a filter by the label
// the picker shows, takes its value from the UI's own option list, and lets the
// UI's report and suggestion code turn it into a request.
import { writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";

const [checkout, api, out] = process.argv.slice(2);
const root = path.resolve(checkout);
const require = createRequire(path.join(root, "package.json"));

const bundle = path.join(root, "node_modules/.cache/ui-requests.cjs");
await require("esbuild").build({
  stdin: {
    contents: `
      export { default as client } from "~/services/api-client";
      export { runReport } from "~/services/report-query";
      export { fetchReportFilterAutocomplete } from "~/services/report-filter-autocomplete";
      export {
        createDefaultReportQuery,
        ALLOCATION_GROUPING_OPTIONS,
        CLOUD_COST_GROUPING_OPTIONS,
      } from "~/types/report";
    `,
    resolveDir: root,
    loader: "ts",
  },
  bundle: true,
  format: "cjs",
  platform: "node",
  tsconfig: path.join(root, "tsconfig.json"),
  define: { "import.meta.env": JSON.stringify({ VITE_BASE_API_URL: api }) },
  outfile: bundle,
  logLevel: "error",
});
const ui = require(bundle);

// Allocation replies are large, so only the fields that show what matched are kept.
function trim(url, body) {
  if (url !== "/allocation/compute" || !Array.isArray(body?.data)) return body;
  return {
    code: body.code,
    data: body.data.map((set) =>
      Object.fromEntries(
        Object.entries(set ?? {}).map(([name, { properties = {} }]) => [
          name,
          {
            controllerKind: properties.controllerKind,
            controller: properties.controller,
            services: properties.services,
          },
        ]),
      ),
    ),
  };
}

let requests = [];
let pending = 0;
function record(config, status, body) {
  pending -= 1;
  requests.push({
    path: config.url,
    params: config.params,
    status,
    reply: trim(config.url, body),
  });
}
ui.client.interceptors.request.use((config) => {
  pending += 1;
  return config;
});
ui.client.interceptors.response.use(
  (response) => {
    record(response.config, response.status, response.data);
    return response;
  },
  (error) => {
    record(error.config, error.response?.status, error.response?.data);
    return Promise.reject(error);
  },
);

// Runs one piece of UI code and returns what it got back and what it sent.
async function capture(run) {
  requests = [];
  let result;
  let error;
  try {
    result = await run();
  } catch (caught) {
    error = caught.message;
  }
  // A cloud cost report sends several requests and fails on the first error.
  while (pending > 0) await new Promise((done) => setTimeout(done, 100));
  requests.sort((a, b) => a.path.localeCompare(b.path));
  return { result, error, requests };
}

const window = "today";

async function tryFilter(layer, label, value) {
  const options =
    layer === "cloudCost" ? ui.CLOUD_COST_GROUPING_OPTIONS : ui.ALLOCATION_GROUPING_OPTIONS;
  const option = options.find((candidate) => candidate.label === label);
  if (!option) throw new Error(`the ${layer} picker has no filter labelled ${label}`);
  const filters = [{ property: option.value, value }];

  const query = { ...ui.createDefaultReportQuery(layer), window, filters };
  if (layer === "allocation") query.groupings = ["pod"];
  const report = await capture(() => ui.runReport({ id: "demo", name: "demo", query }));

  const suggestions = await capture(() =>
    ui.fetchReportFilterAutocomplete({
      layer,
      window,
      field: option.value,
      search: value,
      filters,
      excludeFilterIndex: 0,
    }),
  );

  return {
    layer,
    filter: label,
    pickerValue: option.value,
    typed: value,
    report: {
      error: report.error,
      rows: report.result?.rows.map((row) => row.name),
      requests: report.requests,
    },
    suggestions: {
      error: suggestions.error,
      values: suggestions.result,
      requests: suggestions.requests,
    },
  };
}

// The filters that did not work, then one of each report that already did.
const cases = [
  ["allocation", "Controller", "web"],
  ["allocation", "Deployment", "web"],
  ["allocation", "StatefulSet", "db"],
  ["allocation", "DaemonSet", "agent"],
  ["allocation", "Job", "import"],
  ["allocation", "Service", "web"],
  ["allocation", "label:app.kubernetes.io/name", "shop"],
  ["cloudCost", "Item", "x"],
  ["allocation", "Namespace", "demo"],
  ["cloudCost", "Service", "x"],
];

const results = [];
for (const [layer, label, value] of cases) {
  results.push(await tryFilter(layer, label, value));
}
writeFileSync(path.join(out, "requests.json"), JSON.stringify(results, null, 2) + "\n");

for (const { layer, filter, typed, report, suggestions } of results) {
  console.log(`\n${layer} report, filter "${filter}" is "${typed}"`);
  const sent = report.requests.find((request) => request.params?.filter)?.params.filter;
  const statuses = report.requests.map(({ path, status }) => `${status} ${path}`);
  console.log(`  sent:        filter=${sent}`);
  console.log(`  replies:     ${statuses.join(", ")}`);
  if (report.error) console.log(`  report:      "${report.error}"`);
  else if (report.rows.length === 0) console.log("  report:      no rows");
  else console.log(`  report:      ${report.rows.sort().join(", ")}`);
  const asked = suggestions.requests[0];
  if (!asked) {
    console.log("  suggestions: none, no request is sent");
  } else {
    const list = suggestions.error ?? (suggestions.values.sort().join(", ") || "none");
    const scope = asked.params.filter ? `, filter=${asked.params.filter}` : "";
    console.log(`  suggestions: ${list}  (${asked.status}, field=${asked.params.field}${scope})`);
  }
}
