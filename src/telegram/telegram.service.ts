import { Injectable, Logger, OnModuleDestroy, OnModuleInit } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { Telegraf } from 'telegraf';
import { UsersService } from '../users/users.service';
import { WalletService } from '../wallet/wallet.service';

@Injectable()
export class TelegramService implements OnModuleInit, OnModuleDestroy {
  private readonly logger = new Logger(TelegramService.name);
  private readonly bot: Telegraf;

  constructor(
    private readonly config: ConfigService,
    private readonly users: UsersService,
    private readonly wallet: WalletService,
  ) {
    this.bot = new Telegraf(this.config.getOrThrow<string>('BOT_TOKEN'));
    this.registerHandlers();
  }

  private registerHandlers(): void {
    this.bot.start(async (ctx) => {
      await this.users.findOrCreateByTelegramId(ctx.from.id, ctx.from.username, ctx.from.first_name);
      await ctx.reply(
        '👋 Welcome to Nova VPN.\n\nCommands:\n/wallet — check your balance\n/deposit <amount> — add Toman to your wallet (e.g. /deposit 50000)',
      );
    });

    this.bot.command('wallet', async (ctx) => {
      const user = await this.users.findOrCreateByTelegramId(ctx.from.id, ctx.from.username, ctx.from.first_name);
      const balance = await this.wallet.getBalance(user.id);
      await ctx.reply(`💰 Your balance: ${balance.toLocaleString('en-US')} Toman`);
    });

    this.bot.command('deposit', async (ctx) => {
      const [, amountRaw] = ctx.message.text.split(' ');
      const amountToman = Number.parseInt(amountRaw, 10);

      if (!Number.isFinite(amountToman) || amountToman < 1000) {
        await ctx.reply('Usage: /deposit <amount in Toman>, minimum 1000. Example: /deposit 50000');
        return;
      }

      const user = await this.users.findOrCreateByTelegramId(ctx.from.id, ctx.from.username, ctx.from.first_name);
      const { paymentUrl } = await this.wallet.createDepositRequest(user.id, amountToman);
      await ctx.reply(`💳 Pay ${amountToman.toLocaleString('en-US')} Toman here:\n${paymentUrl}`);
    });

    this.bot.catch((err, ctx) => {
      this.logger.error(`Unhandled error for update ${ctx.updateType}`, err instanceof Error ? err.stack : String(err));
    });
  }

  async onModuleInit(): Promise<void> {
    await this.bot.launch();
    this.logger.log('Telegram bot started (long polling).');
  }

  onModuleDestroy(): void {
    this.bot.stop('shutdown');
  }
}
