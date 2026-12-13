import XCTest
@testable import MicWatch

/// 麦位网格的布局约束测试。
///
/// ## 背景
///
/// 麦位网格的行宽曾经是 322pt，而面板可用宽度只有 316pt
/// （面板 344pt − 左右各 14pt 内边距）。
/// 超出的 6pt 让外层 ScrollView 出现横向滚动条，
/// 面板随之被撑宽 —— 表现就是「展开麦上的人，布局就变了」。
///
/// 修法是把单元格宽度改成 74pt，让每行刚好铺满：
/// 4 × 74 + 3 × 6 = 314pt ≤ 316pt。
final class SeatGridLayoutTests: XCTestCase {

    /// 面板可用宽度
    private let availableWidth: CGFloat = Theme.panelWidth - 14 * 2

    /// 普通行（4 人 + 3 个间距）不能超宽
    func testNormalRowFitsWithinPanel() {
        let rowWidth = SeatGridView.cellWidth * 4 + 6 * 3
        XCTAssertLessThanOrEqual(rowWidth, availableWidth,
                                 "普通行宽 \(rowWidth)pt 超出了可用宽度 \(availableWidth)pt")
    }

    /// 主播行（1 人 + 3 个占位块 + 3 个间距）不能超宽
    func testHostRowFitsWithinPanel() {
        let rowWidth = SeatGridView.hostCellWidth + SeatGridView.cellWidth * 3 + 6 * 3
        XCTAssertLessThanOrEqual(rowWidth, availableWidth,
                                 "主播行宽 \(rowWidth)pt 超出了可用宽度 \(availableWidth)pt")
    }

    /// 主播行与普通行总宽一致，列才对得齐
    func testHostRowAlignsWithNormalRows() {
        let normalWidth = SeatGridView.cellWidth * 4 + 6 * 3
        let hostWidth = SeatGridView.hostCellWidth + SeatGridView.cellWidth * 3 + 6 * 3
        XCTAssertEqual(normalWidth, hostWidth, accuracy: 0.5,
                       "主播行与普通行宽度不一致，列会错位")
    }

    /// 单元格宽度本身必须是正数且合理
    func testCellWidthIsSane() {
        XCTAssertGreaterThan(SeatGridView.cellWidth, 0)
        XCTAssertLessThan(SeatGridView.cellWidth, availableWidth)
    }
}
