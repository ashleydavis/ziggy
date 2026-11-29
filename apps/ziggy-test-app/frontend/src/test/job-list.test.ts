import { applyJobProgress, applyTaskCompleted, clearFinishedJobs, emptyJobList, IJobProgressEvent } from "../lib/job-list";

function progress(jobId: string, progressMessage: string): IJobProgressEvent {
    return {
        type: "job-progress",
        job: {
            id: jobId,
            name: `Job ${jobId}`,
            cancelSource: "source",
        },
        startedAt: 1000,
        progressMessage,
    };
}

describe("job list", () => {
    test("a first job-progress event adds the job", () => {
        const list = applyJobProgress(emptyJobList(), "task-1", progress("a", "starting"));
        expect(list.jobs).toEqual([
            {
                id: "a",
                name: "Job a",
                cancelSource: "source",
                startedAt: 1000,
                progressMessage: "starting",
                finished: false,
            },
        ]);
    });

    test("a later event updates what the job is doing without adding a second job", () => {
        let list = applyJobProgress(emptyJobList(), "task-1", progress("a", "starting"));
        list = applyJobProgress(list, "task-1", progress("a", "halfway"));
        expect(list.jobs.length).toBe(1);
        expect(list.jobs[0].progressMessage).toBe("halfway");
    });

    test("the job is marked finished and stays in the list when its only task completes", () => {
        let list = applyJobProgress(emptyJobList(), "task-1", progress("a", "working"));
        list = applyTaskCompleted(list, "task-1");
        expect(list.jobs.map(job => job.finished)).toEqual([true]);
        expect(list.taskJobIds).toEqual({});
    });

    test("the job is not finished until the last task carrying its id completes", () => {
        let list = applyJobProgress(emptyJobList(), "parent", progress("a", "parent working"));
        list = applyJobProgress(list, "child-1", progress("a", "child working"));
        list = applyJobProgress(list, "child-2", progress("a", "child working"));
        list = applyTaskCompleted(list, "child-1");
        expect(list.jobs[0].finished).toBe(false);
        list = applyTaskCompleted(list, "child-2");
        expect(list.jobs[0].finished).toBe(false);
        list = applyTaskCompleted(list, "parent");
        expect(list.jobs[0].finished).toBe(true);
    });

    test("completing a task that reported no job changes nothing", () => {
        const list = applyJobProgress(emptyJobList(), "task-1", progress("a", "working"));
        expect(applyTaskCompleted(list, "other-task")).toBe(list);
    });

    test("separate jobs are listed in the order they first reported", () => {
        let list = applyJobProgress(emptyJobList(), "t1", progress("a", "x"));
        list = applyJobProgress(list, "t2", progress("b", "y"));
        expect(list.jobs.map(job => job.id)).toEqual(["a", "b"]);
        list = applyTaskCompleted(list, "t1");
        expect(list.jobs.map(job => job.id)).toEqual(["a", "b"]);
    });

    test("clearing drops the finished jobs and keeps the running ones", () => {
        let list = applyJobProgress(emptyJobList(), "t1", progress("a", "x"));
        list = applyJobProgress(list, "t2", progress("b", "y"));
        list = applyTaskCompleted(list, "t1");
        list = clearFinishedJobs(list);
        expect(list.jobs.map(job => job.id)).toEqual(["b"]);
        expect(list.taskJobIds).toEqual({ t2: "b" });
    });
});
