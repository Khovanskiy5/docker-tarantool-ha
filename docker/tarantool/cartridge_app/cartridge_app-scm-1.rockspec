package = 'cartridge_app'
version = 'scm-1'
source  = {
    url = '/dev/null',
}
-- Put any modules your app depends on here
dependencies = {
    'tarantool',
    'lua >= 5.1',
    'checks == 3.4.0-1',
    'cartridge == 2.16.4-1',
    'vshard == 0.1.3-1',
    'metrics == 1.6.1-1',
    'cartridge-metrics-role == 0.1.3-1',
    'cartridge-cli-extensions == 1.1.2-1',
}
build = {
    type = 'none';
}
