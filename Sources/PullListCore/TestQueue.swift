import Foundation

struct TestJob: Sendable {
    let keys: [String]
    let members: [WorkItem]
    let test: CodespaceTest
}

struct WorkQueue: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let title: String
        let since: Date
        let detail: String
        let pr: WorkItem?
    }

    let revision: String
    let waiting: [Row]
    let running: [Row]
    let reruns: [Row]
}

extension AppState {
    var testJobs: [TestJob] {
        let active = codespaceTests.filter { $0.value.status == .queued || $0.value.status == .running }
        let ordered = active.sorted { a, b in
            (a.value.queueOrder ?? 0, a.value.startedAt, a.key) < (b.value.queueOrder ?? 0, b.value.startedAt, b.key)
        }
        var seen = Set<String>()
        var jobs: [TestJob] = []
        for (key, test) in ordered where !seen.contains(key) {
            let pr = pullRequests.first { $0.key == key }
            var keys = [key]
            if let stack = test.stack, stack.contains(key) {
                let eligible = test.status == .queued ? pr.map { testStack(for: $0).map(\.key) } ?? [] : stack
                keys = stack.filter { other in
                    other == key || (!seen.contains(other) && eligible.contains(other)
                        && active[other]?.stack == stack && active[other]?.status == test.status)
                }
            }
            seen.formUnion(keys)
            let members = keys.compactMap { member in pullRequests.first { $0.key == member } }
            jobs.append(TestJob(keys: keys, members: members, test: active[keys[0]] ?? test))
        }
        return jobs
    }

    // A move refers to positions in one Mac process's exact snapshot, not to reusable PR keys.
    func queueRevision(_ jobs: [TestJob]) -> String {
        String(jobs.filter { $0.test.status == .queued }.map { job in
            job.keys.map { codespaceTests[$0]?.queueID }
        }.hashValue)
    }

    var workQueue: WorkQueue {
        let jobs = testJobs
        func row(_ job: TestJob) -> WorkQueue.Row {
            let test = job.test
            let name = job.keys.joined(separator: ", ")
            let title = job.members.first.map { "\(name) · \($0.title)" } ?? name
            let detail = [test.codespace, test.progress].compactMap { $0 }.joined(separator: " · ")
            return .init(id: job.keys[0], title: Redactor.title(title, redacted), since: test.runningSince ?? test.startedAt,
                         detail: Redactor.text(detail, redacted), pr: job.members.first)
        }
        let reruns = queuedReruns.sorted { $0.value.since < $1.value.since }.map { key, rerun in
            let title = pullRequests.first { $0.key == key }.map { "\(key) · \($0.title)" } ?? key
            return WorkQueue.Row(id: key, title: Redactor.title(title, redacted), since: rerun.since,
                                 detail: "Retrying on refresh", pr: nil)
        }
        return WorkQueue(revision: queueRevision(jobs), waiting: jobs.filter { $0.test.status == .queued }.map(row),
                         running: jobs.filter { $0.test.status == .running }.map(row), reruns: reruns)
    }
}
