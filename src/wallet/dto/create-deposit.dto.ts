import { ApiProperty } from '@nestjs/swagger';
import { IsInt, Min } from 'class-validator';

export class CreateDepositDto {
  @ApiProperty({ example: 50000, description: 'Deposit amount in Toman (minimum 1000)' })
  @IsInt()
  @Min(1000)
  amountToman!: number;
}
