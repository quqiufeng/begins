/*
 * 二进制入口：play.sh 起的就是它（配置全走环境变量）。
 *
 * 库模式（-DPLAYER_LIB，编 libplayer.so）不要这个 main —— 引擎由
 * player_api.c 的 engine_thread() 在自己的线程里直接调 player_engine_main()，
 * 进程的主函数归宿主（LuaJIT）所有。
 */
#ifndef PLAYER_LIB
int player_engine_main(int argc, char **argv);

int main(int argc, char **argv)
{
	return player_engine_main(argc, argv);
}
#endif
