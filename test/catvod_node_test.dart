import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/models/site_config.dart';
import 'package:kniephos/models/vod.dart';
import 'package:kniephos/services/js_spider/js_spider_script.dart';
import 'package:kniephos/services/js_spider/node_cat_vod.dart';

void main() {
  test('猫源分区配置压平为 TVBox 根级 sites，并改写 api', () {
    final out = flattenCatVodConfig({
      'video': {
        'sites': [
          {
            'key': 'nodejs_douban',
            'name': '豆瓣',
            'type': 3,
            'api': '/spider/douban/3',
          },
        ],
      },
      'read': {'sites': []},
      'comic': {'sites': []},
      'music': {'sites': []},
      'pan': {'sites': []},
    }, 'abc123');

    final sites = out['sites'] as List;
    expect(sites, hasLength(1));
    expect((sites.single as Map)['api'], 'nodecat://abc123/spider/douban/3');
    // 分区键不能留在根上：ConfigParser 只认 sites / lives 等。
    expect(out.containsKey('video'), isFalse);
  });

  test('猫源缺 api 时按 key 补 /spider/<key>/<type>', () {
    final out = flattenCatVodConfig({
      'config': {
        'sites': {
          'list': [
            {'key': 'nodejs_wogg', 'name': '玩偶', 'type': 3},
          ],
        },
      },
    }, 'id1');

    final site = (out['sites'] as List).single as Map;
    expect(site['api'], 'nodecat://id1/spider/wogg/3');
  });

  test('多分区合并去重，并保留 parses / lives 等根级字段', () {
    final out = flattenCatVodConfig({
      'video': {
        'sites': [
          {'key': 'a', 'type': 3, 'api': '/spider/a/3'},
          {'key': 'dup', 'type': 3, 'api': '/spider/dup/3'},
        ],
      },
      'read': {
        'sites': [
          {'key': 'dup', 'type': 3, 'api': '/spider/dup/3'},
          {'key': 'b', 'type': 3, 'api': '/spider/b/3'},
        ],
      },
      'parses': [
        {'name': 'p', 'type': 1, 'url': 'https://example.test/parse'},
      ],
      'lives': [
        {'name': 'l', 'url': 'https://example.test/live.txt'},
      ],
    }, 'id2');

    final sites = out['sites'] as List;
    expect([for (final site in sites) (site as Map)['key']], ['a', 'dup', 'b']);
    expect(out['parses'], isNotNull);
    expect(out['lives'], isNotNull);
  });

  test('nodecat 站点按 JS 蜘蛛处理，不会误判为 JAR', () {
    const site = SourceBean(
      key: 'nodejs_douban',
      name: '豆瓣',
      type: 3,
      api: 'nodecat://abc123/spider/douban/3',
    );

    expect(site.isJsSpider, isTrue);
    expect(site.isJarSpider, isFalse);
    expect(site.supported, isTrue);
  });

  test('脚本校验拒绝网页、字节码和二进制内容', () {
    expect(
      () => validateCatVodScript(
        '<html>proxy</html>',
        'https://example.test/index.js',
      ),
      throwsA(isA<SourceException>()),
    );
    expect(
      () =>
          validateCatVodScript('//bb binary', 'https://example.test/index.js'),
      throwsA(isA<SourceException>()),
    );
    expect(
      () => validateCatVodScript(
        'abc${String.fromCharCode(0)}def',
        'https://example.test/index.js',
      ),
      throwsA(isA<SourceException>()),
    );
    expect(
      () => validateCatVodScript('var x = 1;', 'https://example.test/index.js'),
      returnsNormally,
    );
  });

  test('Node 错误正文提取结论并移除 URL 查询凭据', () {
    final detail = nodeCatErrorDetail(
      '{"statusCode":403,"error":"java.lang.Exception: 签名服务 HTTP 403",'
          '"debug":"https://user:secret@example.test/sign?token=secret-value"}',
      '',
    );
    expect(detail, 'java.lang.Exception: 签名服务 HTTP 403');
    expect(detail, isNot(contains('secret')));
  });

  test('Node 纯文本错误保留结论但隐藏查询参数', () {
    final detail = nodeCatErrorDetail(
      '请求失败 https://user:password@example.test/sign?token=secret-value&uid=123',
      '',
    );
    expect(detail, contains('example.test/sign'));
    expect(detail, contains('token'));
    expect(detail, isNot(contains('secret-value')));
    expect(detail, isNot(contains('user:password')));
    expect(detail, isNot(contains('uid=123')));
  });

  test('无法识别的 JSON 错误不把完整响应送进日志', () {
    final detail = nodeCatErrorDetail('{"token":"secret-value"}', '');
    expect(detail, isEmpty);
  });

  test('脚本错误信息不暴露 URL 中的账号密码', () {
    expect(
      () => validateCatVodScript(
        '<html></html>',
        'http://user:secret@example.test/index.js?token=private-value',
      ),
      throwsA(
        isA<SourceException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('example.test'),
            isNot(contains('user:secret')),
            isNot(contains('private-value')),
          ),
        ),
      ),
    );
  });

  test('猫源端口按 id 派生且落在专用段位', () {
    const id = 'ad081caa15424a66364d6ab714a446fa';
    final port = catVodStablePort(id);
    expect(port, catVodStablePort(id));
    expect(port, inInclusiveRange(19870, 19929));
    // 与取流 JVM（19970–19999）和本机中继（9978）不重叠。
    expect(port, lessThan(19970));
  });

  test('自指绝对地址改写成稳定的中继路由', () {
    const body =
        '{"vod_pic":"http://127.0.0.1:19935/imageProxy?url=a",'
        '"other":"http://localhost:19935/proxy?do=x",'
        '"keep":"http://127.0.0.1:9978/play","remote":"https://a.test/x"}';
    final out = rewriteCatVodLoopbackUrls(
      body,
      relayBase: 'http://127.0.0.1:9978',
      id: 'abc',
      port: 19935,
    );
    expect(out, contains('http://127.0.0.1:9978/nodecat/abc/imageProxy?url=a'));
    expect(out, contains('http://127.0.0.1:9978/nodecat/abc/proxy?do=x'));
    // 其它端口与远端地址不动。
    expect(out, contains('http://127.0.0.1:9978/play'));
    expect(out, contains('https://a.test/x'));
    expect(out, isNot(contains('19935')));
  });

  test('没有中继基地址时原样返回', () {
    const body = '{"vod_pic":"http://127.0.0.1:19935/imageProxy"}';
    expect(
      rewriteCatVodLoopbackUrls(body, relayBase: '  ', id: 'abc', port: 19935),
      body,
    );
  });
}
