//
//  FLEXingAICaptureViewController.m
//  FlexPatch — 描述采集、AI 证据包导出与规则回导
//

#import "FLEXingAICaptureViewController.h"
#import "FLEXingAICaptureIntent.h"
#import "FLEXingAIContextBuilder.h"
#import "FLEXingAIRuleValidator.h"
#import "FLEXingRuleStore.h"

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
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:alreadySelected ? @"取消选择此规则？" : @"确认高风险规则" message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:alreadySelected ? @"取消选择" : @"确认" style:alreadySelected ? UIAlertActionStyleDefault : UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            if (alreadySelected) [self->_highRiskSelected removeObject:rule.ruleUUID];
            else [self->_highRiskSelected addObject:rule.ruleUUID];
            [self.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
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
    UIViewController *presenter = self.navigationController.topViewController ?: self;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

@end

@interface FLEXingAICaptureViewController ()
@property (nonatomic, strong) FLEXingAICaptureIntent *intent;
@property (nonatomic, strong) FLEXingAIContextBundle *lastBundle;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UITextView *freeTextView;
@property (nonatomic, strong) UILabel *effectValueLabel;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UIActivityIndicatorView *activityIndicator;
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
    self.intent.pageName = @"";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"导入规则" style:UIBarButtonItemStylePlain target:self action:@selector(importTapped)];

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scrollView];
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:stack];

    UILabel *intro = [[UILabel alloc] init];
    intro.numberOfLines = 0;
    intro.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    intro.textColor = UIColor.secondaryLabelColor;
    intro.text = @"在广告仍可见时填写描述。插件会导出单个树形 JSON：包含完整视图树、全部已加载类、App/Framework 类的方法与成员、ViewController 内部对象、规则规范和真实规则示例；不联网、不上传。";
    [stack addArrangedSubview:intro];

    [stack addArrangedSubview:[self fieldLabel:@"一句话描述（必填）"]];
    self.freeTextView = [[UITextView alloc] init];
    self.freeTextView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.freeTextView.layer.cornerRadius = 8;
    self.freeTextView.layer.borderWidth = 0.5;
    self.freeTextView.layer.borderColor = UIColor.separatorColor.CGColor;
    self.freeTextView.text = @"";
    [self.freeTextView.heightAnchor constraintEqualToConstant:84].active = YES;
    [stack addArrangedSubview:self.freeTextView];

    [stack addArrangedSubview:[self textFieldWithLabel:@"页面名称" key:@"pageName"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"时机" key:@"timing"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"参照文案" key:@"anchorText"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"列表序号（从 1 开始，可选）" key:@"listIndexText"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"广告文案/外观（逗号分隔）" key:@"visualText"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"正常内容/反例（逗号分隔）" key:@"negativeText"]];
    [stack addArrangedSubview:[self textFieldWithLabel:@"类名/SDK 线索（可选）" key:@"classText"]];

    [stack addArrangedSubview:[self choiceRowWithTitle:@"广告场景" value:self.intent.scene action:@selector(chooseScene)]];
    [stack addArrangedSubview:[self choiceRowWithTitle:@"期望效果" value:self.intent.expectedEffect action:@selector(chooseEffect)]];
    [stack addArrangedSubview:[self choiceRowWithTitle:@"所在区域" value:self.intent.region action:@selector(chooseRegion)]];

    UIView *screenshotSwitch = [self switchRowWithTitle:@"在 JSON 中嵌入当前窗口截图" value:self.intent.screenshot action:@selector(screenshotChanged:)];
    UIView *privacySwitch = [self switchRowWithTitle:@"文本脱敏（手机号/邮箱/证件号）" value:self.intent.privacyRedact action:@selector(privacyChanged:)];
    [stack addArrangedSubview:screenshotSwitch];
    [stack addArrangedSubview:privacySwitch];

    self.summaryLabel = [[UILabel alloc] init];
    self.summaryLabel.numberOfLines = 0;
    self.summaryLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.summaryLabel.text = @"填写描述后可导出单个树形 JSON 分析文件。";
    [stack addArrangedSubview:self.summaryLabel];

    UIButton *exportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [exportButton setTitle:@"采集并导出 AI 分析树（JSON）" forState:UIControlStateNormal];
    exportButton.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    exportButton.backgroundColor = UIColor.systemBlueColor;
    [exportButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    exportButton.layer.cornerRadius = 10;
    [exportButton.heightAnchor constraintEqualToConstant:50].active = YES;
    [exportButton addTarget:self action:@selector(exportTapped) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:exportButton];

    self.activityIndicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [stack addArrangedSubview:self.activityIndicator];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor constant:-32]
    ]];
    [stack bringSubviewToFront:intro];
    (void)screenshotSwitch; (void)privacySwitch;
}

- (UILabel *)fieldLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    return label;
}

- (UIView *)textFieldWithLabel:(NSString *)title key:(NSString *)key {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 5;
    [row addArrangedSubview:[self fieldLabel:title]];
    UITextField *field = [[UITextField alloc] init];
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.placeholder = title;
    field.tag = key.hash;
    field.accessibilityLabel = title;
    if ([key isEqualToString:@"listIndexText"]) field.keyboardType = UIKeyboardTypeNumberPad;
    [field.heightAnchor constraintEqualToConstant:38].active = YES;
    [field addTarget:self action:@selector(textFieldChanged:) forControlEvents:UIControlEventEditingChanged];
    [row addArrangedSubview:field];
    return row;
}

- (UIView *)choiceRowWithTitle:(NSString *)title value:(NSString *)value action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
    [button setTitle:[NSString stringWithFormat:@"%@：%@", title, value] forState:UIControlStateNormal];
    button.contentEdgeInsets = UIEdgeInsetsMake(10, 12, 10, 12);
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

- (void)chooseScene {
    [self presentChoiceWithTitle:@"广告场景" values:@[@"launch", @"feed", @"detail", @"popup", @"floating", @"interstitial"] current:self.intent.scene handler:^(NSString *value) {
        self.intent.scene = value;
        self.intent.adType = [value isEqualToString:@"launch"] ? @"Launch" : ([value isEqualToString:@"popup"] ? @"Interstitial" : ([value isEqualToString:@"floating"] ? @"Floating" : ([value isEqualToString:@"detail"] ? @"Embedded" : @"Feed")));
    }];
}

- (void)chooseEffect {
    [self presentChoiceWithTitle:@"期望效果" values:@[@"removeClean", @"hideOnly", @"skipWait", @"keepContent"] current:self.intent.expectedEffect handler:^(NSString *value) { self.intent.expectedEffect = value; }];
}

- (void)chooseRegion {
    [self presentChoiceWithTitle:@"所在区域" values:@[@"top", @"middle", @"bottom", @"fullscreen", @"list"] current:self.intent.region handler:^(NSString *value) { self.intent.region = value; }];
}

- (void)presentChoiceWithTitle:(NSString *)title values:(NSArray<NSString *> *)values current:(NSString *)current handler:(void (^)(NSString *value))handler {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *value in values) {
        [sheet addAction:[UIAlertAction actionWithTitle:[value isEqualToString:current] ? [@"✓ " stringByAppendingString:value] : value style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            handler(value);
            [self refreshChoiceLabels];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)refreshChoiceLabels {
    // 重建按钮标题，避免保留过期字段引用。
    for (UIView *view in self.scrollView.subviews) {
        if ([view isKindOfClass:UIStackView.class]) {
            for (UIView *child in ((UIStackView *)view).arrangedSubviews) {
                if ([child isKindOfClass:UIButton.class] && ((UIButton *)child).titleLabel.text.length) {
                    UIButton *button = (UIButton *)child;
                    if ([button.titleLabel.text containsString:@"广告场景："]) [button setTitle:[NSString stringWithFormat:@"广告场景：%@", self.intent.scene] forState:UIControlStateNormal];
                    if ([button.titleLabel.text containsString:@"期望效果："]) [button setTitle:[NSString stringWithFormat:@"期望效果：%@", self.intent.expectedEffect] forState:UIControlStateNormal];
                    if ([button.titleLabel.text containsString:@"所在区域："]) [button setTitle:[NSString stringWithFormat:@"所在区域：%@", self.intent.region] forState:UIControlStateNormal];
                }
            }
        }
    }
}

- (void)textFieldChanged:(UITextField *)field {
    NSString *label = field.accessibilityLabel;
    if ([label isEqualToString:@"页面名称"]) {
        self.intent.pageName = field.text;
    } else if ([label isEqualToString:@"时机"]) {
        self.intent.timing = field.text;
    } else if ([label isEqualToString:@"参照文案"]) {
        self.intent.anchorText = field.text;
    } else if ([label isEqualToString:@"列表序号（从 1 开始，可选）"]) {
        self.intent.listIndex = field.text.integerValue;
    } else if ([label isEqualToString:@"广告文案/外观（逗号分隔）"]) {
        self.intent.visualCues = [self cuesFromString:field.text];
    } else if ([label isEqualToString:@"正常内容/反例（逗号分隔）"]) {
        self.intent.negativeCues = [self cuesFromString:field.text];
    } else if ([label isEqualToString:@"类名/SDK 线索（可选）"]) {
        self.intent.classCues = [self cuesFromString:field.text];
    }
}

- (NSArray<NSString *> *)cuesFromString:(NSString *)text {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@",，、;；\n"]]) {
        NSString *value = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (value.length && ![result containsObject:value]) [result addObject:value];
    }
    return result;
}

- (void)screenshotChanged:(UISwitch *)sender { self.intent.screenshot = sender.isOn; }
- (void)privacyChanged:(UISwitch *)sender { self.intent.privacyRedact = sender.isOn; }

- (void)exportTapped {
    self.intent.freeText = self.freeTextView.text;
    if (!self.intent.isValid) {
        [self showAlert:@"请先描述广告" message:@"例如：首页推荐流第三条，带“广告”角标和“了解更多”按钮，不能误伤正常推荐内容。"];
        return;
    }
    self.navigationItem.rightBarButtonItem.enabled = NO;
    [self.activityIndicator startAnimating];
    self.summaryLabel.text = @"正在主线程采集完整视图树和运行时类目录…";
    FLEXingAICaptureIntent *intent = [self.intent copy];
    __weak typeof(self) weakSelf = self;

    // UIKit 视图、响应链和对象 ivar 只能在主线程安全读取；先让进度 UI 完成一次绘制。
    dispatch_async(dispatch_get_main_queue(), ^{
        FLEXingAIContextBundle *bundle = [FLEXingAIContextBuilder buildBundleWithIntent:intent];
        if (bundle.nodeCount == 0) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf.activityIndicator stopAnimating];
            strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
            strongSelf.summaryLabel.text = @"没有采集到可用的 App 窗口。";
            [strongSelf showAlert:@"无法采集当前屏幕" message:@"请回到广告页面，确认目标 App 仍在前台后再导出。"];
            return;
        }

        // JSON 序列化和文件写入放到后台，避免完整类目录导致界面卡死。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *data = [FLEXingAIContextBuilder dataForBundle:bundle];
            NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
            formatter.dateFormat = @"yyyyMMdd-HHmm";
            NSString *filename = [NSString stringWithFormat:@"FLEXingAIAnalysis-%@-%@.json", NSBundle.mainBundle.bundleIdentifier.lastPathComponent ?: @"App", [formatter stringFromDate:NSDate.date]];
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:filename];
            NSError *error = nil;
            BOOL ok = data.length > 0 && [data writeToFile:path options:NSDataWritingAtomic error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf.activityIndicator stopAnimating];
                strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
                if (!ok) {
                    strongSelf.summaryLabel.text = @"导出失败，请返回广告页面重试。";
                    [strongSelf showAlert:@"导出失败" message:error.localizedDescription ?: @"JSON 写入失败。"];
                    return;
                }
                strongSelf.lastBundle = bundle;
                strongSelf.summaryLabel.text = [NSString stringWithFormat:@"已生成单个 JSON：%lu 个视图节点 · %lu 个可达对象 · %lu 个已加载类 · %lu 个详细类 · %lu 个方法 · 约 %lu tokens · %@", (unsigned long)bundle.nodeCount, (unsigned long)bundle.objectCount, (unsigned long)bundle.loadedClassCount, (unsigned long)bundle.classCount, (unsigned long)bundle.methodCount, (unsigned long)bundle.estimatedTokens, [NSByteCountFormatter stringFromByteCount:data.length countStyle:NSByteCountFormatterCountStyleFile]];
                UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
                activity.popoverPresentationController.sourceView = strongSelf.view;
                activity.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(strongSelf.view.bounds), CGRectGetMidY(strongSelf.view.bounds), 1, 1);
                activity.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *activityError) {
                    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
                };
                [strongSelf presentViewController:activity animated:YES completion:nil];
            });
        });
    });
}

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
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
