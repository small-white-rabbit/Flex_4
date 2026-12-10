//
//  FLEXingAICaptureViewController.m
//  FlexPatch — 简化版 AI 分析采集页
//
//  · 只保留「关注目标（当前页面 UI / 搜索类）」+「可选描述」+ 两个开关。
//    时机、参照文案、页面名称、列表序号、正反面线索、场景 / 效果 / 区域等全部移除。
//  · 采集分阶段进行，页面显示进度、阶段、耗时；耗时久给出提示，可随时取消，20 秒自动停止。
//

#import "FLEXingAICaptureViewController.h"
#import "FLEXingAICaptureIntent.h"
#import "FLEXingAIContextBuilder.h"
#import "FLEXingAITargetPickerController.h"
#import "FLEXingAIRuleValidator.h"
#import "FLEXingRuleStore.h"
#import "FLEXingDataFlowAnalyzer.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"

@interface FLEXingAICancelToken : NSObject
@property (nonatomic) BOOL cancelled;
@end
@implementation FLEXingAICancelToken
@end

#pragma mark - 规则导入预览（保持不变）

@interface FLEXingAIImportPreviewController : UITableViewController
- (instancetype)initWithResult:(FLEXingAIRuleValidationResult *)result;
@end

@implementation FLEXingAIImportPreviewController {
    FLEXingAIRuleValidationResult *_result;
    NSMutableSet<NSString *> *_selected;
    NSMutableSet<NSString *> *_highRiskSelected;
}

- (instancetype)initWithResult:(FLEXingAIRuleValidationResult *)result {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _result = result;
        _selected = [NSMutableSet set];
        for (FLEXingRule *rule in result.rules) [_selected addObject:rule.ruleUUID];
        _highRiskSelected = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"AI 规则导入预览";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveTapped)];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return _result.rules.count;
    if (section == 1) return _result.confirmationRules.count;
    return MAX(1, (NSInteger)_result.rejected.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"通过（可保存，规则仍为禁用状态）", @"高风险动作（需逐条确认）", @"被拒绝"][(NSUInteger)section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"保存只写入规则列表，不会自动启用。请回到目标 App 验证后再手动启用。";
    if (section == 1) return _highRiskSelected.count > 0 ? @"已选中的高风险规则仅保存为禁用状态，仍需真机验证。" : @"逐条点击高风险规则并确认后才会加入保存列表。";
    if (_result.warnings.count) return [_result.warnings componentsJoinedByString:@"\n"];
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AIRulePreview"];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 0;
    if (indexPath.section == 2) {
        if (_result.rejected.count == 0) {
            cell.textLabel.text = @"没有规则被拒绝";
            cell.detailTextLabel.text = @"";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        NSDictionary *item = _result.rejected[(NSUInteger)indexPath.row];
        cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@", item[@"clientRuleId"] ?: [item[@"index"] description], item[@"reason"] ?: @"校验失败"];
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    FLEXingRule *rule = indexPath.section == 0 ? _result.rules[(NSUInteger)indexPath.row] : _result.confirmationRules[(NSUInteger)indexPath.row];
    cell.textLabel.text = rule.name ?: rule.className;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ · 置信度 %ld · %@",
                                 FLEXingRuleLayerShortName(rule.layer), FLEXingRuleActionDisplayName(rule.action),
                                 rule.className ?: @"", (long)rule.detectionConfidence, rule.note ?: @""];
    BOOL selected = indexPath.section == 0 ? [_selected containsObject:rule.ruleUUID] : [_highRiskSelected containsObject:rule.ruleUUID];
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) return;
    if (indexPath.section == 1) {
        FLEXingRule *rule = _result.confirmationRules[(NSUInteger)indexPath.row];
        BOOL alreadySelected = [_highRiskSelected containsObject:rule.ruleUUID];
        NSString *message = [NSString stringWithFormat:@"%@ · %@\n\n可能移除视图、拦截网络、坍缩 Cell 或改变行高。确认后仅保存为禁用规则，仍需真机验证。", rule.name ?: @"", FLEXingRuleActionDisplayName(rule.action)];
        // 自绘面板：注入进程里的系统弹窗底色经常透明，只剩几个字看不清。
        __weak typeof(self) weakSelf = self;
        FLEXingShowConfirm(alreadySelected ? @"取消选择此规则？" : @"确认高风险规则",
                           message,
                           alreadySelected ? @"取消选择" : @"确认",
                           @"取消",
                           !alreadySelected,
                           ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (alreadySelected) [strongSelf->_highRiskSelected removeObject:rule.ruleUUID];
            else [strongSelf->_highRiskSelected addObject:rule.ruleUUID];
            [strongSelf.tableView reloadData];
        });
        return;
    }
    FLEXingRule *rule = _result.rules[(NSUInteger)indexPath.row];
    if ([_selected containsObject:rule.ruleUUID]) [_selected removeObject:rule.ruleUUID];
    else [_selected addObject:rule.ruleUUID];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)saveTapped {
    NSMutableArray *toSave = [NSMutableArray array];
    for (FLEXingRule *rule in _result.rules) if ([_selected containsObject:rule.ruleUUID]) [toSave addObject:rule];
    for (FLEXingRule *rule in _result.confirmationRules) if ([_highRiskSelected containsObject:rule.ruleUUID]) [toSave addObject:rule];
    if (toSave.count == 0) {
        [self showAlert:@"没有选中的规则" message:@"请至少勾选一条通过项，或确认高风险项。"];
        return;
    }
    [self.navigationItem setRightBarButtonItem:nil animated:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL saved = [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:toSave error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!saved) {
                self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveTapped)];
                [self showAlert:@"保存失败" message:error.localizedDescription ?: @"规则未写入。"];
                return;
            }
            [self.navigationController popToRootViewControllerAnimated:YES];
            [self showAlertOnRoot:@"已保存 AI 规则" message:[NSString stringWithFormat:@"已保存 %lu 条规则，全部保持禁用。请在目标 App 真机验证后手动启用。", (unsigned long)toSave.count]];
        });
    });
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    [self showAlertOnRoot:title message:message];
}

- (void)showAlertOnRoot:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end

#pragma mark - 采集页

@interface FLEXingAICaptureViewController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) FLEXingAICaptureIntent *intent;
@property (nonatomic, strong) FLEXingAIContextBundle *lastBundle;
@property (nonatomic, strong) UITextView *freeTextView;
@property (nonatomic, strong) UILabel *selectedClassesLabel;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UIButton *exportButton;
@property (nonatomic, strong) UIScrollView *contentScrollView;
@property (nonatomic, strong) UIStackView *progressContainer;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UILabel *phaseLabel;
@property (nonatomic, strong) UILabel *elapsedLabel;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, strong) NSDate *startDate;
@property (nonatomic, strong) FLEXingAICancelToken *cancelToken;
@property (nonatomic) BOOL capturing;
@property (nonatomic, strong) UILabel *multiStageLabel;
@property (nonatomic, copy) NSString *lastBaselineText;
@end

@implementation FLEXingAICaptureViewController

- (instancetype)initForCurrentBundle {
    self = [super initWithNibName:nil bundle:nil];
    if (self) self.title = @"FlexPatch — 导出AI分析包";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.intent = [FLEXingAICaptureIntent new];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"导入规则" style:UIBarButtonItemStylePlain target:self action:@selector(importTapped)];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.contentScrollView = scrollView;
    [self.view addSubview:scrollView];
    // 描述框是多行 UITextView，回车只是换行，键盘没有自带收起入口。
    // 点空白处也能收；cancelsTouchesInView=NO 保证按钮 / 开关照常可点。
    UITapGestureRecognizer *tapToDismiss = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tapToDismiss.cancelsTouchesInView = NO;
    tapToDismiss.delegate = self;
    [scrollView addGestureRecognizer:tapToDismiss];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];

    UILabel *intro = [[UILabel alloc] init];
    intro.numberOfLines = 0;
    intro.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    intro.textColor = UIColor.secondaryLabelColor;
    intro.text = @"导出单个树形 JSON：完整视图树、全部已加载类、关注类的完整方法与成员、ViewController 内部对象、规则规范与真实规则示例。不联网、不上传。";
    [stack addArrangedSubview:intro];

    // ── 关注目标 ──────────────────────────────────────────────
    [stack addArrangedSubview:[self sectionLabel:@"关注目标（可选）"]];
    UIStackView *buttonRow = [[UIStackView alloc] init];
    buttonRow.axis = UILayoutConstraintAxisHorizontal;
    buttonRow.distribution = UIStackViewDistributionFillEqually;
    buttonRow.spacing = 10;
    [buttonRow addArrangedSubview:[self actionButton:@"选取当前页面 UI" action:@selector(pickPageUI)]];
    [buttonRow addArrangedSubview:[self actionButton:@"搜索添加类" action:@selector(searchClasses)]];
    NSLayoutConstraint *buttonRowHeight = [buttonRow.heightAnchor constraintEqualToConstant:44];
    buttonRowHeight.active = YES;
    [stack addArrangedSubview:buttonRow];

    self.selectedClassesLabel = [[UILabel alloc] init];
    self.selectedClassesLabel.numberOfLines = 0;
    self.selectedClassesLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.selectedClassesLabel.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:self.selectedClassesLabel];
    [self refreshSelectedClassesLabel];

    // ── 可选描述 ──────────────────────────────────────────────
    [stack addArrangedSubview:[self sectionLabel:@"一句话描述（可选）"]];
    self.freeTextView = [[UITextView alloc] init];
    self.freeTextView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.freeTextView.layer.cornerRadius = 8;
    self.freeTextView.layer.borderWidth = 0.5;
    self.freeTextView.layer.borderColor = UIColor.separatorColor.CGColor;
    self.freeTextView.text = @"";
    self.freeTextView.inputAccessoryView = [self keyboardDoneAccessory];
    NSLayoutConstraint *freeTextHeight = [self.freeTextView.heightAnchor constraintEqualToConstant:64];
    freeTextHeight.active = YES;
    [stack addArrangedSubview:self.freeTextView];

    // ── 开关 ──────────────────────────────────────────────────
    [stack addArrangedSubview:[self switchRowWithTitle:@"在 JSON 中嵌入当前窗口截图（额外耗时）" value:self.intent.screenshot action:@selector(screenshotChanged:)]];
    [stack addArrangedSubview:[self switchRowWithTitle:@"文本脱敏（手机号/邮箱/证件号）" value:self.intent.privacyRedact action:@selector(privacyChanged:)]];
    [stack addArrangedSubview:[self switchRowWithTitle:@"扫描类引用关系（额外耗时，可取消）" value:self.intent.includeClassReferences action:@selector(classReferencesChanged:)]];

    // ── 多阶段采集（可选）──────────────────────────────────────────────
    // 一次性快照说明不了「广告是怎么进来的」：基线 + 导出 = 生命周期对比；
    // 列表运行时观察 = 有限时长记录 indexPath → Cell → 模型与数据源调用，用于定位数据入口。
    [stack addArrangedSubview:[self sectionLabel:@"多阶段采集（可选）"]];
    UIStackView *stageRow = [[UIStackView alloc] init];
    stageRow.axis = UILayoutConstraintAxisHorizontal;
    stageRow.distribution = UIStackViewDistributionFillEqually;
    stageRow.spacing = 10;
    [stageRow addArrangedSubview:[self actionButton:@"记录生命周期基线" action:@selector(recordLifecycleBaseline)]];
    [stageRow addArrangedSubview:[self actionButton:@"列表运行时观察 30 秒" action:@selector(startListObservation)]];
    NSLayoutConstraint *stageRowHeight = [stageRow.heightAnchor constraintEqualToConstant:44];
    stageRowHeight.active = YES;
    [stack addArrangedSubview:stageRow];
    self.multiStageLabel = [[UILabel alloc] init];
    self.multiStageLabel.numberOfLines = 0;
    self.multiStageLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.multiStageLabel.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:self.multiStageLabel];
    [self refreshMultiStageLabel];

    // ── 进度区 ────────────────────────────────────────────────
    self.progressContainer = [[UIStackView alloc] init];
    self.progressContainer.axis = UILayoutConstraintAxisVertical;
    self.progressContainer.spacing = 6;
    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    [self.progressContainer addArrangedSubview:self.progressView];
    self.phaseLabel = [[UILabel alloc] init];
    self.phaseLabel.numberOfLines = 0;
    self.phaseLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    [self.progressContainer addArrangedSubview:self.phaseLabel];
    self.elapsedLabel = [[UILabel alloc] init];
    self.elapsedLabel.numberOfLines = 0;
    self.elapsedLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.elapsedLabel.textColor = UIColor.secondaryLabelColor;
    [self.progressContainer addArrangedSubview:self.elapsedLabel];
    self.progressContainer.hidden = YES;
    [stack addArrangedSubview:self.progressContainer];

    // ── 结果 / 导出 ────────────────────────────────────────────
    self.summaryLabel = [[UILabel alloc] init];
    self.summaryLabel.numberOfLines = 0;
    self.summaryLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.summaryLabel.text = @"可直接导出当前页面；选中关注类后会优先给出这些类的完整方法元数据。";
    [stack addArrangedSubview:self.summaryLabel];

    self.exportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.exportButton setTitle:@"采集并导出 AI 分析树（JSON）" forState:UIControlStateNormal];
    self.exportButton.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    self.exportButton.backgroundColor = UIColor.systemBlueColor;
    [self.exportButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.exportButton.layer.cornerRadius = 10;
    NSLayoutConstraint *exportHeight = [self.exportButton.heightAnchor constraintEqualToConstant:50];
    exportHeight.active = YES;
    [self.exportButton addTarget:self action:@selector(exportTapped) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.exportButton];

    [NSLayoutConstraint activateConstraints:@[
        [scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:scrollView.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.widthAnchor constant:-32]
    ]];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(keyboardFrameWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshMultiStageLabel];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.view endEditing:YES];
    if (self.capturing && (self.isMovingFromParentViewController || self.isBeingDismissed)) {
        self.cancelToken.cancelled = YES;
    }
}

- (void)dealloc {
    [self.progressTimer invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - 键盘：编辑描述不遮挡「采集并导出」

/// 键盘上方常驻「完成」按钮：UITextView 的 return 键是换行，
/// 没有它时用户输完描述根本收不回键盘，底部导出按钮一直被盖住。
- (UIView *)keyboardDoneAccessory {
    UIToolbar *bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.view.bounds), 44)];
    UIBarButtonItem *space = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
    bar.items = @[space, done];
    [bar sizeToFit];
    return bar;
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

/// 点输入框 / 按钮 / 开关时不要顺手把键盘收掉，否则刚点描述框就被 endEditing 打断。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view && view != self.contentScrollView) {
        if ([view isKindOfClass:UITextView.class] || [view isKindOfClass:UIControl.class]) return NO;
        view = view.superview;
    }
    return YES;
}

/// scrollView 底部约束到 view.bottom，键盘与它的交集高度就是需要补的 inset。
/// 不补的话 contentSize 滚到底也够不到导出按钮，看起来就是「按钮被遮住且选不了」。
- (void)keyboardFrameWillChange:(NSNotification *)note {
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    if (CGRectIsEmpty(endFrame)) return;
    CGRect inView = [self.view convertRect:endFrame fromView:nil];
    CGFloat overlap = CGRectGetMaxY(self.contentScrollView.frame) - CGRectGetMinY(inView);
    // contentInsetAdjustmentBehavior=Automatic 时系统还会叠加 safeArea，
    // 先扣掉，避免键盘收起方向留出一段多余空白。
    CGFloat bottom = MAX(0, overlap - self.view.safeAreaInsets.bottom);
    [self setKeyboardBottomInset:bottom duration:[note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]];
}

- (void)keyboardWillHide:(NSNotification *)note {
    [self setKeyboardBottomInset:0 duration:[note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]];
}

- (void)setKeyboardBottomInset:(CGFloat)bottom duration:(NSTimeInterval)duration {
    UIScrollView *scrollView = self.contentScrollView;
    if (!scrollView) return;
    if (duration <= 0) duration = 0.25;
    [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        UIEdgeInsets inset = scrollView.contentInset;
        inset.bottom = bottom;
        scrollView.contentInset = inset;
        UIEdgeInsets indicator = scrollView.verticalScrollIndicatorInsets;
        indicator.bottom = bottom;
        scrollView.verticalScrollIndicatorInsets = indicator;
        [scrollView layoutIfNeeded];
    } completion:nil];
}

#pragma mark - 视图构建

- (UILabel *)sectionLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    return label;
}

- (UIButton *)actionButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15];
    button.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    button.layer.cornerRadius = 8;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIView *)switchRowWithTitle:(NSString *)title value:(BOOL)value action:(SEL)action {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    label.numberOfLines = 0;
    [row addArrangedSubview:label];
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = value;
    toggle.accessibilityLabel = title;
    [toggle addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [row addArrangedSubview:toggle];
    return row;
}

- (void)refreshSelectedClassesLabel {
    NSUInteger count = self.intent.focusClassNames.count;
    if (count == 0) {
        self.selectedClassesLabel.text = @"未选择：导出完整当前页面。可点上方按钮挑选广告显示层类。";
        return;
    }
    NSArray<NSString *> *names = self.intent.focusClassNames;
    NSUInteger limit = MIN(names.count, 6);
    NSMutableArray<NSString *> *shown = [NSMutableArray array];
    for (NSUInteger i = 0; i < limit; i++) [shown addObject:names[i]];
    NSString *text = [shown componentsJoinedByString:@"、"];
    if (names.count > limit) text = [text stringByAppendingFormat:@" 等 %lu 个类", (unsigned long)names.count];
    self.selectedClassesLabel.text = [NSString stringWithFormat:@"已选：%@", text];
}

#pragma mark - 目标选择

- (void)openPickerWithMode:(NSUInteger)mode {
    FLEXingAITargetPickerController *picker = [[FLEXingAITargetPickerController alloc] initWithSelectedClassNames:self.intent.focusClassNames];
    picker.preferredMode = mode;
    __weak typeof(self) weakSelf = self;
    picker.onConfirm = ^(NSArray<NSString *> *classNames) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.intent.focusClassNames = classNames ?: @[];
        [strongSelf refreshSelectedClassesLabel];
    };
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)pickPageUI { [self openPickerWithMode:0]; }
- (void)searchClasses { [self openPickerWithMode:1]; }

#pragma mark - 开关

- (void)screenshotChanged:(UISwitch *)sender { self.intent.screenshot = sender.isOn; }
- (void)privacyChanged:(UISwitch *)sender { self.intent.privacyRedact = sender.isOn; }
- (void)classReferencesChanged:(UISwitch *)sender { self.intent.includeClassReferences = sender.isOn; }

#pragma mark - 多阶段采集

- (void)refreshMultiStageLabel {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (self.lastBaselineText.length > 0) [lines addObject:self.lastBaselineText];
    if (FLEXingDataFlowListObservationActive()) {
        [lines addObject:[NSString stringWithFormat:@"列表运行时观察进行中，剩余约 %.0f 秒：请关闭本页去滑动 / 点击列表，再回来导出。",
                          FLEXingDataFlowListObservationRemaining()]];
    }
    if (lines.count == 0) {
        [lines addObject:@"基线：广告出现前点一次，出现 / 刷新后再导出，分析包 lifecycle 给出前后差异。"
                         @"观察：对当前可见列表的数据源做 30 秒只读观察，记录 indexPath → Cell → 模型，到期自动摘除。"];
    }
    self.multiStageLabel.text = [lines componentsJoinedByString:@"\n"];
}

- (void)recordLifecycleBaseline {
    NSDictionary *brief = [FLEXingAIContextBuilder recordLifecycleBaselineWithLabel:@"baseline"];
    self.lastBaselineText = [NSString stringWithFormat:@"已记录基线：%@ 个视图 · %@ 个列表 · %@ 个可见 Cell。",
                             brief[@"viewCount"] ?: @0, brief[@"listCount"] ?: @0, brief[@"visibleCellCount"] ?: @0];
    [self refreshMultiStageLabel];
    FLEXingShowNotice(@"已记录生命周期基线",
        @"等广告出现或列表刷新后，回到本页点「采集并导出」，分析包的 lifecycle.diff 会列出新增 / 消失的类、列表行数变化和换位的 Cell。");
}

- (void)startListObservation {
    NSDictionary *result = FLEXingDataFlowStartListObservation(nil, 30.0);
    NSString *error = result[@"error"];
    if (error.length > 0) {
        FLEXingShowNotice(@"无法启动列表观察", error);
        return;
    }
    NSUInteger listCount = [result[@"listCount"] unsignedIntegerValue];
    NSUInteger hookCount = [result[@"activeHooks"] unsignedIntegerValue];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (listCount == 0) {
        [lines addObject:@"当前页面没有可见的 UITableView / UICollectionView。请回到广告所在的列表页再启动。"];
    } else {
        [lines addObject:[NSString stringWithFormat:@"已对 %lu 个列表启动 %.0f 秒只读观察（%lu 个钩子）。",
                          (unsigned long)listCount, [result[@"durationSeconds"] doubleValue], (unsigned long)hookCount]];
        [lines addObject:@"请关闭本页，在 App 里上下滑动、必要时点一下广告附近的条目，然后回来点「采集并导出」。"];
    }
    NSArray *skipped = [result[@"skipped"] isKindOfClass:NSArray.class] ? result[@"skipped"] : @[];
    NSUInteger shown = 0;
    for (NSDictionary *row in skipped) {
        if (shown++ >= 3) break;
        [lines addObject:[NSString stringWithFormat:@"未观察：%@ -%@（%@）", row[@"class"] ?: @"?", row[@"selector"] ?: @"?", row[@"reason"] ?: @""]];
    }
    [self refreshMultiStageLabel];
    FLEXingShowNotice(@"列表运行时观察", [lines componentsJoinedByString:@"\n"]);
}

#pragma mark - 导出

- (void)exportTapped {
    if (self.capturing) {
        [self cancelCapture];
        return;
    }
    [self startCapture];
}

- (void)startCapture {
    self.intent.freeText = self.freeTextView.text ?: @"";
    self.capturing = YES;
    self.cancelToken = [FLEXingAICancelToken new];
    self.startDate = [NSDate date];
    self.progressContainer.hidden = NO;
    self.progressView.progress = 0.02;
    self.phaseLabel.text = @"正在准备采集…";
    self.elapsedLabel.text = @"已用时 0.0 秒";
    self.summaryLabel.text = @"正在采集，界面保持可响应，可随时取消。";
    [self.exportButton setTitle:@"取消采集" forState:UIControlStateNormal];
    self.exportButton.backgroundColor = UIColor.systemRedColor;
    self.navigationItem.rightBarButtonItem.enabled = NO;

    __weak typeof(self) weakSelf = self;
    FLEXingAICancelToken *token = self.cancelToken;
    // 1.7.32（审查 F2-15）：scheduledTimerWithTimeInterval: 已经把定时器加进了
    // default mode，再 addTimer:forMode:NSRunLoopCommonModes 会让它在 default mode
    // 下每周期触发两次（elapsed 走得飞快、20 秒上限提前命中）。
    // 改用 timerWithTimeInterval:（不自动入 RunLoop），只手动加一次 CommonModes ——
    // default 与 scroll tracking 都能触发，且每周期只触发一次。
    self.progressTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { [timer invalidate]; return; }
        NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:strongSelf.startDate];
        NSString *hint;
        if (elapsed < 3.0) hint = @"采集按批次进行，界面不会卡住。";
        else if (elapsed < 8.0) hint = @"数据量较大，仍在采集；可点「取消采集」随时停止并导出已采集部分。";
        else if (elapsed < 20.0) hint = @"已自动限制采集范围，正在收尾…";
        else {
            token.cancelled = YES;
            hint = @"已超过 20 秒，自动停止并导出已采集部分。";
        }
        strongSelf.elapsedLabel.text = [NSString stringWithFormat:@"已用时 %.1f 秒 · %@", elapsed, hint];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.progressTimer forMode:NSRunLoopCommonModes];

    FLEXingAICaptureIntent *intent = [self.intent copy];
    [FLEXingAIContextBuilder buildBundleWithIntent:intent
                                         progress:^(FLEXingAICapturePhase phase, NSUInteger done, NSUInteger total, NSString *message) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf updateProgressForPhase:phase done:done total:total message:message];
    }
                                        cancelled:^BOOL{
        return token.cancelled;
    }
                                       completion:^(FLEXingAIContextBundle *bundle) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf handleCaptureResult:bundle];
    }];
}

- (NSString *)phaseName:(FLEXingAICapturePhase)phase {
    switch (phase) {
        case FLEXingAICapturePhasePreparing: return @"准备中";
        case FLEXingAICapturePhaseViewTree: return @"采集视图树";
        case FLEXingAICapturePhaseObjectGraph: return @"整理对象图";
        case FLEXingAICapturePhaseClassIndex: return @"建立运行时类索引";
        case FLEXingAICapturePhaseClassDetails: return @"导出类方法元数据";
        case FLEXingAICapturePhaseFinalizing: return @"组装分析树";
        case FLEXingAICapturePhaseClassReferences: return @"扫描类引用关系";
    }
    return @"采集";
}

- (void)updateProgressForPhase:(FLEXingAICapturePhase)phase done:(NSUInteger)done total:(NSUInteger)total message:(NSString *)message {
    double ratio = total > 0 ? (double)done / (double)total : 1.0;
    if (ratio < 0) ratio = 0;
    if (ratio > 1) ratio = 1;
    double fraction = ((double)phase + ratio) / 7.0;
    if (fraction > 0.97) fraction = 0.97;
    self.progressView.progress = (float)fraction;
    NSString *detail = message.length > 0 ? message : [self phaseName:phase];
    self.phaseLabel.text = [NSString stringWithFormat:@"%@ · %@（%lu / %lu）", [self phaseName:phase], detail, (unsigned long)done, (unsigned long)total];
}

- (void)cancelCapture {
    self.cancelToken.cancelled = YES;
    self.phaseLabel.text = @"正在停止…将保留已采集部分";
    self.summaryLabel.text = @"正在停止采集…";
}

- (void)handleCaptureResult:(FLEXingAIContextBundle *)bundle {
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    self.capturing = NO;
    [self.exportButton setTitle:@"采集并导出 AI 分析树（JSON）" forState:UIControlStateNormal];
    self.exportButton.backgroundColor = UIColor.systemBlueColor;
    self.navigationItem.rightBarButtonItem.enabled = YES;
    self.progressView.progress = 1.0;

    self.lastBundle = bundle;
    if (bundle.nodeCount == 0) {
        self.phaseLabel.text = bundle.cancelled ? @"已取消采集" : @"采集失败";
        self.summaryLabel.text = bundle.cancelled ? @"采集已取消，没有可导出的数据。" : @"没有采集到可用的 App 窗口。";
        [self showAlert:bundle.cancelled ? @"已取消采集" : @"无法采集当前屏幕"
                message:bundle.cancelled ? @"已停止采集，未生成分析文件。" : @"请回到广告页面，确认目标 App 仍在前台后再导出。"];
        return;
    }
    self.phaseLabel.text = [NSString stringWithFormat:@"采集完成 · %lu 毫秒", (unsigned long)bundle.elapsedMilliseconds];
    self.summaryLabel.text = @"正在生成 JSON 文件…";

    FLEXingAIContextBundle *capturedBundle = bundle;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *data = [FLEXingAIContextBuilder dataForBundle:capturedBundle];
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"yyyyMMdd-HHmm";
        NSString *filename = [NSString stringWithFormat:@"FLEXingAIAnalysis-%@-%@.json", NSBundle.mainBundle.bundleIdentifier.lastPathComponent ?: @"App", [formatter stringFromDate:NSDate.date]];
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:filename];
        NSError *error = nil;
        BOOL ok = data.length > 0 && [data writeToFile:path options:NSDataWritingAtomic error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!ok) {
                strongSelf.summaryLabel.text = @"导出失败，请返回广告页面重试。";
                [strongSelf showAlert:@"导出失败" message:error.localizedDescription ?: @"JSON 写入失败。"];
                return;
            }
            NSString *prefix = capturedBundle.cancelled ? @"已停止采集，仅导出已采集部分。" : @"已生成单个 JSON：";
            strongSelf.summaryLabel.text = [NSString stringWithFormat:@"%@ %lu 个视图节点 · %lu 个对象 · %lu 个已加载类 · %lu 个详细类 · %lu 个方法 · 约 %lu tokens · %@%@",
                                            prefix,
                                            (unsigned long)capturedBundle.nodeCount, (unsigned long)capturedBundle.objectCount,
                                            (unsigned long)capturedBundle.loadedClassCount, (unsigned long)capturedBundle.classCount,
                                            (unsigned long)capturedBundle.methodCount, (unsigned long)capturedBundle.estimatedTokens,
                                            [NSByteCountFormatter stringFromByteCount:data.length countStyle:NSByteCountFormatterCountStyleFile],
                                            capturedBundle.truncated ? @" · 已按上限收窄" : @""];
            // 走统一分享出口：系统面板 / 存储到「文件」/ 拷贝，崩了也能退回文件通道。
            NSURL *fileURL = [NSURL fileURLWithPath:path];
            FLEXingPresentShareMenu(strongSelf, strongSelf.view, @[fileURL], nil, @"AI 分析包", ^{
                [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            });
        });
    });
}

#pragma mark - 规则导入

- (void)importTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.json", @"public.text", @"public.data"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL access = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (access) [url stopAccessingSecurityScopedResource];
    if (!self.lastBundle) {
        [self showAlert:@"请先完成一次采集" message:@"AI 规则必须引用本页导出的完整分析树。请先导出 JSON，再导入对应 rules.json。"];
        return;
    }
    NSError *error = nil;
    FLEXingAIRuleValidationResult *result = nil;
    BOOL valid = [FLEXingAIRuleValidator validateData:data evidence:self.lastBundle result:&result error:&error];
    if (!valid) {
        [self showAlert:@"规则校验失败" message:error.localizedDescription ?: @"无法解析 AI 输出。"];
        return;
    }
    FLEXingAIImportPreviewController *preview = [[FLEXingAIImportPreviewController alloc] initWithResult:result];
    [self.navigationController pushViewController:preview animated:YES];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end
