package com.gaozimeng.vela.android.data

import com.gaozimeng.vela.android.net.LinkState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.launch

/**
 * 按配对记住上次连着时 Mac 的契约修订号(存盘),没连着时照它给功能入口:在路上也能先选好、连上就发。
 * 跟手机上别的存档放在一起:换一台 Mac 读不到上一台的,解除配对一起删。
 */
class RememberedRevision(
    private val scope: CoroutineScope,
    private val archive: LocalArchive,
    private val pairing: Flow<Pairing?>,
    private val link: StateFlow<LinkState>,
) {
    private val _revision = MutableStateFlow<Int?>(null)

    /** 这台 Mac 现在或上次的修订号;从没连上过是 null */
    val revision: StateFlow<Int?> = _revision.asStateFlow()

    fun start() {
        scope.launch {
            pairing.distinctUntilChangedBy { it?.archiveId }.collectLatest { current ->
                _revision.value = null
                if (current == null) return@collectLatest
                _revision.value = archive.read(LocalArchive.Slot.Revision, current.archiveId) { it.decodeToString().toInt() }
                link.collect { state ->
                    val seen = (state as? LinkState.Connected)?.version?.contractRevision ?: return@collect
                    if (seen != _revision.value) {
                        _revision.value = seen
                        archive.write(LocalArchive.Slot.Revision, current.archiveId, seen.toString().toByteArray())
                    }
                }
            }
        }
    }
}
