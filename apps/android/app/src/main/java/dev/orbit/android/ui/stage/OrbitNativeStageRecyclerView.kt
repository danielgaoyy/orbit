package dev.orbit.android.ui.stage

import android.content.Context
import android.util.TypedValue
import android.view.ViewGroup
import androidx.appcompat.widget.AppCompatTextView
import androidx.core.text.PrecomputedTextCompat
import androidx.core.widget.TextViewCompat
import androidx.recyclerview.widget.DiffUtil
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.ListAdapter
import androidx.recyclerview.widget.RecyclerView
import java.util.concurrent.Executors

/**
 * Native View-system Stage Virtualization & Async `PrecomputedTextCompat` Host (`RFC §4.4`).
 *
 * Architectural properties:
 * 1. **`itemAnimator = null` + Exact Anchor Scroll Preservation**: Disables default item change
 *    cross-fade animations during 30–60Hz token streaming and restores `(anchorIndex + prependedCount,
 *    anchorTopPx)` via `LinearLayoutManager.scrollToPositionWithOffset` for `0.0px` upward pagination jumps.
 * 2. **Off-Main-Thread `PrecomputedTextCompat`**: Computes HarfBuzz glyph shaping and line-breaking
 *    asynchronously on a bounded background thread pool (`PRECOMPUTE_EXECUTOR`) and binds directly into
 *    pooled `AppCompatTextView.setTextFuture(...)`, eliminating UI-thread layout jank while keeping 100%
 *    native Android selection handles, magnifier, `ActionMode`, and TalkBack accessibility.
 */
data class OrbitPrecomputedStageTextItem(
    val rowKey: String,
    val contentRevision: Long,
    val text: CharSequence,
    val textColorArgb: Int,
    val textSizeSp: Float = 15f,
    val isMonospace: Boolean = false,
    val selectable: Boolean = true,
)

object OrbitStagePaginationAnchor {
    /**
     * Compute the new adapter position for an existing visible anchor after `prependedCount` older
     * items are inserted at index `0`, preserving the exact pixel offset (`anchorTopOffsetPx`).
     */
    fun computeAdjustedAnchorIndex(previousFirstVisibleIndex: Int, prependedCount: Int): Int {
        if (previousFirstVisibleIndex < 0) return 0
        if (prependedCount <= 0) return previousFirstVisibleIndex
        return previousFirstVisibleIndex + prependedCount
    }
}

class OrbitNativeStageRecyclerView(context: Context) : RecyclerView(context) {
    private val linearLayoutManager = LinearLayoutManager(context, VERTICAL, false)
    private val stageAdapter = OrbitPrecomputedStageAdapter()
    private var pendingPrependedCount: Int = 0
    private var pendingAnchorPos: Int = NO_POSITION
    private var pendingAnchorTopPx: Int = 0

    init {
        layoutManager = linearLayoutManager
        itemAnimator = null
        setHasFixedSize(false)
        setItemViewCacheSize(12)
        recycledViewPool.setMaxRecycledViews(VIEW_TYPE_PROSE, 24)
        recycledViewPool.setMaxRecycledViews(VIEW_TYPE_MONO, 16)
        adapter = stageAdapter
    }

    /**
     * Submit an updated list of stage items; when `prependedCount > 0`, accumulates any in-flight
     * upward prepend count so concurrent streaming tail updates never drop anchor restoration.
     */
    fun submitStageItems(items: List<OrbitPrecomputedStageTextItem>, prependedCount: Int = 0) {
        if (prependedCount > 0) {
            if (pendingPrependedCount == 0) {
                val anchorPos = linearLayoutManager.findFirstVisibleItemPosition()
                val anchorView = if (anchorPos != NO_POSITION) {
                    linearLayoutManager.findViewByPosition(anchorPos)
                } else {
                    null
                }
                pendingAnchorPos = anchorPos
                pendingAnchorTopPx = (anchorView?.top ?: paddingTop) - paddingTop
            }
            pendingPrependedCount += prependedCount
        }
        stageAdapter.submitList(items) {
            val totalPrepended = pendingPrependedCount
            val anchor = pendingAnchorPos
            val topOffset = pendingAnchorTopPx
            pendingPrependedCount = 0
            pendingAnchorPos = NO_POSITION
            pendingAnchorTopPx = 0
            if (totalPrepended > 0 && anchor != NO_POSITION) {
                val adjusted = OrbitStagePaginationAnchor.computeAdjustedAnchorIndex(
                    previousFirstVisibleIndex = anchor,
                    prependedCount = totalPrepended,
                )
                linearLayoutManager.scrollToPositionWithOffset(adjusted, topOffset)
            }
        }
    }

    companion object {
        internal const val VIEW_TYPE_PROSE = 1
        internal const val VIEW_TYPE_MONO = 2

        internal val PRECOMPUTE_EXECUTOR = Executors.newFixedThreadPool(2) { runnable ->
            Thread(runnable, "orbit-precomputed-text").apply {
                isDaemon = true
                priority = Thread.NORM_PRIORITY
            }
        }
    }
}

private class OrbitPrecomputedStageAdapter :
    ListAdapter<OrbitPrecomputedStageTextItem, OrbitPrecomputedTextViewHolder>(DIFF_CALLBACK) {

    override fun getItemViewType(position: Int): Int =
        if (getItem(position).isMonospace) {
            OrbitNativeStageRecyclerView.VIEW_TYPE_MONO
        } else {
            OrbitNativeStageRecyclerView.VIEW_TYPE_PROSE
        }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): OrbitPrecomputedTextViewHolder {
        val tv = AppCompatTextView(parent.context).apply {
            layoutParams = RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            )
            typeface = if (viewType == OrbitNativeStageRecyclerView.VIEW_TYPE_MONO) {
                android.graphics.Typeface.MONOSPACE
            } else {
                android.graphics.Typeface.SANS_SERIF
            }
            includeFontPadding = false
        }
        return OrbitPrecomputedTextViewHolder(tv)
    }

    override fun onBindViewHolder(holder: OrbitPrecomputedTextViewHolder, position: Int) {
        holder.bind(getItem(position))
    }

    companion object {
        private val DIFF_CALLBACK = object : DiffUtil.ItemCallback<OrbitPrecomputedStageTextItem>() {
            override fun areItemsTheSame(
                oldItem: OrbitPrecomputedStageTextItem,
                newItem: OrbitPrecomputedStageTextItem,
            ): Boolean = oldItem.rowKey == newItem.rowKey

            override fun areContentsTheSame(
                oldItem: OrbitPrecomputedStageTextItem,
                newItem: OrbitPrecomputedStageTextItem,
            ): Boolean =
                oldItem.contentRevision == newItem.contentRevision &&
                    oldItem.textColorArgb == newItem.textColorArgb &&
                    oldItem.textSizeSp == newItem.textSizeSp &&
                    oldItem.isMonospace == newItem.isMonospace &&
                    oldItem.selectable == newItem.selectable
        }
    }
}

private class OrbitPrecomputedTextViewHolder(
    private val textView: AppCompatTextView,
) : RecyclerView.ViewHolder(textView) {

    fun bind(item: OrbitPrecomputedStageTextItem) {
        textView.setTextColor(item.textColorArgb)
        textView.setTextSize(TypedValue.COMPLEX_UNIT_SP, item.textSizeSp)
        if (textView.isTextSelectable != item.selectable) {
            textView.setTextIsSelectable(item.selectable)
        }
        val params = TextViewCompat.getTextMetricsParams(textView)
        val future = PrecomputedTextCompat.getTextFuture(
            item.text,
            params,
            OrbitNativeStageRecyclerView.PRECOMPUTE_EXECUTOR,
        )
        textView.setTextFuture(future)
    }
}
