//
//  FLEXingPatchListViewController.h
//  FLEXingManager
//
//  「测试台」页：顶部 App 图标滚轮只列出有规则的 App，默认选中最近添加规则的 App；
//  下方模块只显示该 App 的规则（应用名 + 已启用/总数 + 箭头 + 应用操作菜单），默认展开不收纳。
//  导航栏搜索框常驻，搜索范围严格限定为当前选中 App 内已添加的规则（名称 / 类名 / 方法名），
//  不跨 App 查找；切换 App 时自动清空关键词并退出搜索激活态。
//  支持即时启停、编辑、复制与删除。
//

#import <UIKit/UIKit.h>

@interface FLEXingPatchListViewController : UITableViewController
@end
