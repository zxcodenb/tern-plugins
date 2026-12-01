--!strict
local web = require("../lib/web")
local checks = 0
local function equal(actual: any, expected: any)
	assert(actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
	checks += 1
end

local response = assert(web.response("HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200 OK\r\nSet-Cookie: _csrf=first; Path=/\r\nset-cookie: session=opaque; HttpOnly\r\nSet-Cookie: _csrf=last; Path=/\r\nContent-Type: application/json\r\n\r\n{\"ok\":true}\n200"))
equal(response.status, 200)
equal(response.cookies._csrf, "last")
equal(response.cookies.session, "opaque")
equal(response.headers["content-type"], "application/json")
equal(response.body, '{"ok":true}')
equal(web.response("not an HTTP response\n200"), nil)
equal(web.response("HTTP/1.1 200 OK\r\n\r\nmissing status"), nil)
local redirect = assert(web.response("HTTP/1.1 303 See Other\r\nLocation: /user/login\r\n\r\n\n303"))
equal(redirect.headers.location, "/user/login")

-- Exported cookies must be scoped to this server, installation prefix and TLS.
local export = table.concat({
	"# Netscape HTTP Cookie File",
	"#HttpOnly_git.example\tFALSE\t/gitea\tFALSE\t0\tsession\tprivate-value",
	"git.example\tFALSE\t/\tFALSE\t0\t_csrf\tcsrf-value",
	"git.example\tFALSE\t/gitea\tFALSE\t100\texpired\told",
	"git.example\tFALSE\t/gitea2\tFALSE\t0\tother_path\twrong",
	"git.example.evil\tTRUE\t/\tFALSE\t0\tother_host\twrong",
	"git.example\tFALSE\t/\tTRUE\t0\tsecure\tsecure-value",
}, "\n")
local cookies = assert(web.cookie_file(export, "http://git.example:3000/gitea/team/app/actions/runs/1/jobs/0", 100))
equal(cookies.session, "private-value")
equal(cookies._csrf, "csrf-value")
equal(cookies.expired, nil)
equal(cookies.other_path, nil)
equal(cookies.other_host, nil)
equal(cookies.secure, nil)
equal(assert(web.cookie_file(export, "https://git.example/gitea/team/app", 100)).secure, "secure-value")
equal(web.cookie_file("git.example\tFALSE\t/\tTRUE\t0\tsession\tx", "http://git.example/gitea", 100), nil)
equal(web.cookie_file("git.example\tFALSE\t/gitea\tFALSE\t0\tsession\tx", "http://git.example/gitea-other", 100), nil)
equal(web.cookie_file(".git.example\tTRUE\t/\tFALSE\t0\tsession\tx", "https://child.git.example/repo", 100) ~= nil, true)
equal(web.cookie_file("git.example\tFALSE\t/\tFALSE\t0\tsession\tx", "https://child.git.example/repo", 100), nil)
equal(web.cookie_file("session=not-netscape", "https://git.example/repo", 100), nil)
equal(web.cookie_file("git.example\tFALSE\t/\tFALSE\t0\tsession\tbad;value", "https://git.example/repo", 100), nil)

-- Unknown statuses stay visible; malformed steps/cursors never reach the UI.
local function view(): any
	return {
		state = {
			run = { done = false, status = "running", jobs = { { id = 1, name = "deploy", status = "running", duration = "2s" } } },
			currentJob = { title = "deploy", detail = "运行中", steps = { { summary = "Health check", status = "running", duration = "1s" } } },
		},
		logs = { stepsLog = { { step = 0, cursor = 1, started = 100, lines = { { index = 1, message = "正在部署😀", timestamp = 100.5 } } } } },
	}
end
local good = view()
equal(web.validate(good), good)
equal(good.logs.stepsLog[1].lines[1].message, "正在部署😀")
local empty = view()
empty.state.currentJob.steps, empty.logs.stepsLog = {}, {}
equal(web.validate(empty), empty)
local unknown = view()
unknown.state.currentJob.steps[1].status = "server-new-status"
equal(web.validate(unknown), unknown)
local ended = view()
ended.state.run.done, ended.state.run.status = true, "failure"
equal(web.validate(ended), ended)
equal(web.validate({}), nil)
local no_steps = view()
no_steps.state.currentJob.steps = tern.json.null
equal(web.validate(no_steps), nil)
local bad_step = view()
bad_step.logs.stepsLog[1].step = 1
equal(web.validate(bad_step), nil)
local negative = view()
negative.logs.stepsLog[1].cursor = -1
equal(web.validate(negative), nil)
local nan = view()
nan.logs.stepsLog[1].cursor = 0 / 0
equal(web.validate(nan), nil)
local repeated = view()
table.insert(repeated.logs.stepsLog[1].lines, repeated.logs.stepsLog[1].lines[1])
equal(web.validate(repeated), nil)
local ahead = view()
ahead.logs.stepsLog[1].lines[1].index = 2
equal(web.validate(ahead), nil)
local broken = view()
broken.state.currentJob.steps[1].duration = nil
equal(web.validate(broken), nil)
local missing_job = view()
missing_job.state.run.jobs = nil
equal(web.validate(missing_job), nil)
print(string.format("PASS: %d web-session scope, response and step-cursor assertions", checks))
