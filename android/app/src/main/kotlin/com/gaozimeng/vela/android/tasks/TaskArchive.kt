package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskSnapshot

/** 存档里最多留最近这么多张 */
private const val ARCHIVED_CARDS = 40

/**
 * 存进手机的那一份:只留最近的已结束卡。没结束的不存——再打开时它多半已经往前走了,
 * 摆出来会一直写着「进行中」、计时还在跳;对话里那一行先只写是哪一件,连上就补齐。翻页的游标也不存,重连就作废了。
 */
fun TaskState.toArchive(limit: Int = ARCHIVED_CARDS): TaskSnapshot =
    TaskSnapshot
        .newBuilder()
        .addAllCards(cards.filter { it.column.isFinished() }.takeLast(limit))
        .build()

/** 存着的那一份摆回列表状态 */
fun taskStateFromArchive(saved: TaskSnapshot): TaskState = TaskState(cards = saved.cardsList)
