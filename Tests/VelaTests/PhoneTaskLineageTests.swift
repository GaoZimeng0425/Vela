import Foundation
import RemoteBridge
import RemoteBridgeProto
import TaskBoard
import Testing
@testable import Vela

/// 手机契约里的家谱(ADR-0044):谁派的、在不在等、等待那一步不计步数、早结束而下面还在跑的停得了
@MainActor
@Suite("PhoneTaskSource 的家谱", .timeLimit(.minutes(1)))
struct PhoneTaskLineageTests {
    private typealias Rig = PhoneTaskSourceTests.Rig

    private func dispatch(_ script: inout PhoneTaskSourceTests.TaskScript, _ id: String, by parent: String? = nil) {
        let by = parent.map { #","by":"\#($0)""# } ?? ""
        script.add("task.desktop", id, from: parent == nil ? "main" : "desktop", body: #"{"instruction":"做 \#(id)"\#(by)}"#)
    }

    @Test("派它的任务号与「在等」下发;等待那一步留在步进里、不计步数")
    func lineageFields() throws {
        let rig = Rig()
        try rig.apply { script in
            dispatch(&script, "t1")
            script.progress("t1", "start")
            script.progress("t1", "step", tool: "act", note: "走一步")
            dispatch(&script, "c1", by: "t1")
            script.progress("t1", "step", tool: "dispatch_task", note: "在等 1 件", callID: "wait-ab", ok: true)
        }
        let parent = try rig.contract("t1")
        let child = try rig.contract("c1")
        #expect(child.hasDispatchedBy && child.dispatchedBy == "t1" && !child.waiting)
        #expect(!parent.hasDispatchedBy && parent.hasWaiting && parent.waiting)
        #expect(parent.stepCount == 1 && parent.steps.count == 2 && parent.steps.last?.action == "在等")
        #expect(rig.source.cards().first { $0.taskID == "t1" } == parent)
    }

    @Test("在等的走了下一步、或收场了,就不算在等")
    func notWaitingAnymore() throws {
        let rig = Rig()
        try rig.apply { script in
            for id in ["t1", "t2"] {
                dispatch(&script, id)
                script.progress(id, "start")
                script.progress(id, "step", tool: "dispatch_task", note: "在等 1 件", callID: "wait-ab", ok: true)
            }
            script.progress("t1", "step", tool: "act", note: "接着做")
            script.failed("t2", reason: "stopped")
        }
        #expect(try !rig.contract("t1").waiting && !rig.contract("t2").waiting)
    }

    @Test("停止:自己早结束、整棵里还有没做完的放行;整棵都结束的仍回已结束;看板记号成环走得完")
    func stopEndedParent() throws {
        let rig = Rig()
        try rig.apply { script in
            dispatch(&script, "t1")
            dispatch(&script, "c1", by: "t1")
            dispatch(&script, "g1", by: "c1")
            script.completed("c1", conclusion: "好")
            script.completed("t1", conclusion: "好")
            dispatch(&script, "t2")
            dispatch(&script, "c2", by: "t2")
            script.completed("c2", conclusion: "好")
            script.completed("t2", conclusion: "好")
            dispatch(&script, "loop", by: "loop")
            script.completed("loop", conclusion: "好")
        }
        #expect(rig.source.stop(taskID: "t1") == .issued && rig.source.stop(taskID: "c1") == .issued)
        #expect(rig.source.stop(taskID: "t2") == .finished && rig.source.stop(taskID: "loop") == .finished)
        #expect(rig.stopped == ["t1", "c1"])
        rig.setStoppable(false)
        #expect(rig.source.stop(taskID: "t1") == .notReady)
    }
}
