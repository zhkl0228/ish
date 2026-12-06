#import "TimeZoneViewController.h"
#import "CurrentRoot.h"
#import "UIViewController+Extras.h"

@implementation TimeZoneViewController {
    NSArray<NSString *> *_names;
    NSArray<NSString *> *_filteredNames;
    NSDictionary<NSString *, NSString *> *_cities;
    NSString *_selectedName;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = NSLocalizedString(@"Time Zone", @"Guest time zone setting");
    NSMutableSet *names = [NSMutableSet setWithArray:NSTimeZone.knownTimeZoneNames];
    [names addObject:@"UTC"];
    _names = [names.allObjects sortedArrayUsingSelector:@selector(compare:)];
    _filteredNames = _names;
    _selectedName = FsTimeZoneName();

    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = NSLocale.currentLocale;
    formatter.dateFormat = @"VVV"; // Localized exemplar city, e.g. Shanghai.
    NSMutableDictionary *cities = [NSMutableDictionary new];
    NSDate *now = NSDate.date;
    for (NSString *name in _names) {
        formatter.timeZone = [NSTimeZone timeZoneWithName:name];
        cities[name] = [name isEqualToString:@"UTC"] ? name : [formatter stringFromDate:now];
    }
    _cities = cities;

    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = searchController.searchBar.text;
    if (query.length == 0) {
        _filteredNames = _names;
    } else {
        NSMutableArray *matches = [NSMutableArray new];
        for (NSString *name in _names) {
            if ([name localizedStandardContainsString:query] || [_cities[name] localizedStandardContainsString:query])
                [matches addObject:name];
        }
        _filteredNames = matches;
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return _filteredNames.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"TimeZone"];
    if (cell == nil)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"TimeZone"];
    NSString *name = _filteredNames[indexPath.row];
    cell.textLabel.text = _cities[name];
    cell.detailTextLabel.text = [name isEqualToString:cell.textLabel.text] ? nil : name;
    cell.accessoryType = [name isEqualToString:_selectedName] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *name = _filteredNames[indexPath.row];
    int err = FsSetTimeZone(name);
    if (err == 0) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        NSString *message = [NSString localizedStringWithFormat:
                NSLocalizedString(@"Could not set %@ (guest error %d).", @"Time zone change failed"), name, -err];
        NSError *error = [NSError errorWithDomain:@"iSH" code:err userInfo:@{NSLocalizedDescriptionKey: message}];
        [self presentError:error title:self.title];
    }
}

@end
